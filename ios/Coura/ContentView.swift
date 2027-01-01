import SwiftUI

// The account screens (OnboardingViews.swift): welcome, the new account's identity and name, or
// recovery; then home.
// Groups already answered "left" this session (a group I left, added to again).
@MainActor var leftRejected = Set<String>()
// When each account last tried to publish its keys again (a failure is retried 10 min later).
@MainActor var prekeysTriedAt: [String: Date] = [:]

struct ContentView: View {
    @EnvironmentObject var account: Account
    @State private var showNamePrompt = false
    @ObservedObject private var lock = AppLock.shared
    @ObservedObject private var disguise = Disguise.shared
    @AppStorage("coura.backup.offer") private var backupOffer = false
    @ObservedObject private var groupRecovery = GroupRecovery.shared
    @Environment(\.scenePhase) private var scenePhase
    // Privacy → Incognito keyboard (Android IME_FLAG_NO_PERSONALIZED_LEARNING): the keyboard neither
    // corrects nor learns what is typed in COURA, in every field.
    @AppStorage("coura.pref.incognitoKeyboard") private var incognito = true

    var body: some View {
        content
            .autocorrectionDisabled(incognito)
            .onAppear { TorService.shared.start(atLaunch: true); NetworkStatus.shared.start() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { lock.didEnterBackground(); disguise.backToCover(); FileTransfer.clearOpened(); BackgroundCheck.schedule() }
                if phase == .active { lock.willEnterForeground(); Notifier.shared.expire() }
                Notifier.shared.appActive = phase == .active
            }
    }

    @ViewBuilder private var content: some View {
        if account.hasAccount && account.onboardingCode == nil && !account.showRegeneratedCode && !showNamePrompt {
            // The app lock covers everything while locked (Android LockScreen).
            MainView()
                .overlay(alignment: .topLeading) {
                    // For the UI tests: the account's ID and the publishing result, not shown.
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement().accessibilityIdentifier("publishStatus").accessibilityLabel(account.publishStatus)
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement().accessibilityIdentifier("homeId").accessibilityLabel(account.couraId ?? "")
                }
                .overlay { CallOverlay() }
                .overlay(alignment: .top) { GroupRingBanner() }
                .overlay { GroupCallOverlay() }
                .overlay { LinkOverlays() }
                .overlay { GroupJoinOverlays() }
                // COURA links opened from outside (coura://…) or tapped in a message.
                .onOpenURL { CallLinkSignals.shared.open($0) }
                .environment(\.openURL, OpenURLAction { url in
                    if url.scheme == "coura" || url.host == CouraLink.host { CallLinkSignals.shared.open(url); return .handled }
                    return .systemAction
                })
                .overlay { if lock.locked && !disguise.covering { LockScreenView() } }
                // Disguise mode: the cover first, COURA after the secret gesture.
                .overlay { if disguise.covering { DisguiseCover() } }
                // Just recovered: the conversation backup is offered first.
                .overlay { if backupOffer { BackupOfferView { backupOffer = false } } }
                .overlay {
                    if let o = groupRecovery.offer {
                        GroupRejoinOfferView(name: o.invite.name, onDecline: { groupRecovery.decline(o.id) }, onJoin: { groupRecovery.join(o.id) })
                    }
                }
                .overlay { if let r = groupRecovery.refused { GroupAddRefusedView(refused: r) } }
        } else if showNamePrompt {
            DisplayNamePromptView { showNamePrompt = false }
        } else if account.hasAccount {
            // A new account (then its name), or a new ID after "Generate a new ID" (no name asked).
            IdentityView(id: account.couraId, code: account.recoveryCode, isRegeneration: account.showRegeneratedCode) {
                if account.showRegeneratedCode { account.showRegeneratedCode = false } else { account.onboardingCode = nil; showNamePrompt = true }
            }
        } else {
            // The code shows at once; the ID fills in once derived (Argon2id, about a second).
            WelcomeView(onNewUser: { code in
                account.onboardingCode = code
                Task { try? await account.open(withCode: code) }
            })
            .overlay { if let code = account.onboardingCode { IdentityView(id: nil, code: code, onConfirm: {}) } }
            // Adding a second account: back to the other one.
            .overlay(alignment: .topLeading) {
                if Accounts.shared.ids.contains(where: { $0 != account.space.id }) {
                    Button {
                        let other = Accounts.shared.ids.first { $0 != account.space.id } ?? "primary"
                        let me = account.space.id
                        Accounts.shared.switchTo(other)
                        Accounts.shared.removed(me)
                    } label: {
                        Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                    .accessibilityIdentifier("cancelAddAccount")
                    .padding(.leading, 4)
                }
            }
        }
    }
}

// Runs while an account is open: publishes its directory entry and Signal keys, then reads its
// messages every 5 s into the chat store (Publisher.swift, Inbox.swift).
struct SessionRunner: ViewModifier {
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @StateObject private var inbox = Inbox()
    @ObservedObject private var accounts = Accounts.shared
    @State private var pendingControls: [(Inbox.Control, Int)] = []

    // Android's rules (CouraInitializer special messages): a deletion or an edit only touches a
    // message received from that sender in their conversation; a reaction, any message of it.
    // True once handled (or impossible), false while its message is missing.
    private func apply(_ c: Inbox.Control) -> Bool {
        // The peer chose this conversation's delay: a neutral line when it changes ("-1" alone,
        // "follow your default", is always followed by the actual delay).
        // The peer opened one of my view-once messages.
        if c.type == "viewOnceOpened" {
            if let mid = c.body["messageId"] as? String { chats.setOpened(mid, peer: c.from) }
            return true
        }
        if c.type == "conversation-ttl-update" {
            guard chats.conversation(c.from) != nil else { return true }
            let received = (c.body["messageTtl"] as? NSNumber)?.int64Value ?? -1
            let after: Int64? = received < 0 ? nil : received
            let before = chats.conversation(c.from)?.ttl
            chats.setTtl(after, peer: c.from)
            if let after, after != before { chats.addNotice(ConversationTtl.notice(after, by: chats.conversation(c.from)?.name ?? c.from), peer: c.from) }
            return true
        }
        let at = (c.body["at"] as? NSNumber)?.int64Value ?? c.ts
        // Group instructions: from a member of that group, about a message of it (their own for an
        // edit or a deletion).
        if c.type.hasPrefix("group_") {
            guard let gid = c.body["groupId"] as? String, let g = groups.group(gid) else { return true }
            guard g.members.contains(c.from) else { return true }
            // Cleared for everyone: by its administrator only.
            if c.type == "group_clear_discussion" { if g.isAdmin(c.from) { groups.clear(gid) }; return true }
            let mid = (c.type == "group_msg_deleted" ? c.body["deletedMsgId"] : c.body["id"]) as? String ?? ""
            guard let target = groups.message(mid, group: gid) else { return false }
            switch c.type {
            // Pinned by an administrator, for every member.
            case "group_pin":
                if g.isAdmin(c.from) {
                    let pin = c.body["pin"] as? Bool ?? true
                    if groups.applyPin(mid, group: gid, pinned: pin, at: at, durSec: (c.body["dur"] as? NSNumber)?.int64Value ?? 0) && pin {
                        let name = chats.conversation(c.from).map { $0.name } ?? c.from
                        groups.addNotice("📌 " + String(localized: "\(name) pinned a message", bundle: AppLanguage.bundle), group: gid, preview: false)
                    }
                }
            // A member's vote; the author closing their own poll (Android group_poll_vote / _close).
            case "group_poll_vote":
                if let spec = PollSpec.parse(json: target.poll) {
                    PollStore.shared.apply("g:" + gid, msg: mid, poll: spec, voter: c.from, choices: (c.body["c"] as? [Int]) ?? [],
                                           other: c.body["o"] as? Bool ?? false, otherText: c.body["x"] as? String, at: at)
                }
            case "group_poll_close":
                if target.senderId == c.from, !target.sent, var spec = PollSpec.parse(json: target.poll), spec.closedAt == nil || spec.closedAt! > at / 1000 {
                    spec.closedAt = at / 1000
                    groups.setPoll(spec.json, message: mid, group: gid)
                }
            case "group_react":
                groups.applyReaction(mid, group: gid, reactor: c.from, emoji: c.body["e"] as? String ?? "", at: at)
            case "group_msg_edited":
                if let text = c.body["text"] as? String, target.senderId == c.from, !target.sent,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    groups.applyEdit(mid, group: gid, text: text, at: at, poll: PollSpec.parse(c.body["poll"] as? [String: Any])?.json)
                }
            case "group_msg_deleted":
                if target.senderId == c.from, !target.sent {
                    if c.body["trace"] as? Bool == true && AccountSpace.current.defaults.bool(forKey: "coura.pref.deleteTrace") { groups.replaceWithTrace(mid, group: gid) }
                    else { groups.deleteMessages([mid], group: gid) }
                }
            default: break
            }
            return true
        }
        guard let id = c.body["id"] as? String, let target = chats.message(id, peer: c.from) else { return false }
        switch c.type {
        case "deleted":
            // A trace only when both sides keep one (Android traceForDeletion).
            if !target.sent {
                if c.body["trace"] as? Bool == true && AccountSpace.current.defaults.bool(forKey: "coura.pref.deleteTrace") { chats.replaceWithTrace(id, peer: c.from) }
                else { chats.deleteMessages([id], peer: c.from) }
            }
        case "edited":
            if let text = c.body["text"] as? String, !target.sent, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               // Within the edit window, with a margin for clocks (Android applyMessageEdit).
               at - target.ts < Reactions.editWindowMs + Reactions.editClockMarginMs {
                chats.applyEdit(id, peer: c.from, text: text, at: at, poll: PollSpec.parse(c.body["poll"] as? [String: Any])?.json)
            }
        case "pin":
            // Pinned or unpinned by the other side, for both; a pin leaves the neutral line.
            let pin = c.body["pin"] as? Bool ?? true
            let dur = (c.body["dur"] as? NSNumber)?.int64Value ?? 0
            if chats.applyPin(id, peer: c.from, pinned: pin, at: at, durSec: dur) && pin {
                let name = chats.conversation(c.from).map { $0.name } ?? c.from
                chats.addNotice("📌 " + String(localized: "\(name) pinned a message", bundle: AppLanguage.bundle), peer: c.from)
            }
        case "react":
            chats.applyReaction(id, peer: c.from, reactor: c.from, emoji: c.body["e"] as? String ?? "", at: at)
        case "poll_vote":
            if let spec = PollSpec.parse(json: target.poll) {
                PollStore.shared.apply("c:" + c.from, msg: id, poll: spec, voter: c.from, choices: (c.body["c"] as? [Int]) ?? [],
                                       other: c.body["o"] as? Bool ?? false, otherText: c.body["x"] as? String, at: at)
            }
        case "poll_close":
            if !target.sent, var spec = PollSpec.parse(json: target.poll), spec.closedAt == nil || spec.closedAt! > at / 1000 {
                spec.closedAt = at / 1000
                chats.setPoll(spec.json, message: id, peer: c.from)
            }
        default: break
        }
        return true
    }

    func body(content: Content) -> some View {
        content
            // Back online: pending sends go at once (Android NetworkStatus subscribers).
            .onReceive(NotificationCenter.default.publisher(for: NetworkStatus.restored)) { _ in
                account.space.run { Outbox.retry(account: account, chats: chats, groups: groups) }
            }
            // This account now on screen: the call screens answer as it, and a call that rang for it
            // meanwhile reaches them.
            .onChange(of: accounts.shown.id) { _, shownId in
                guard shownId == account.space.id, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
                account.space.run { configureEngines(id: id, pub: pub, sk: sk) }
                accounts.replayCallSignals(for: shownId)
            }
            // Again with a new identity (Generate a new ID). Bound to this account's space: what it
            // reads and keeps is its own, whichever account is on screen.
            .task(id: account.couraId) { await account.space.perform {
                guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
                do {
                    let r = try await Publisher.publishIdentity(couraId: id, pubkeyHex: pub, privkey: sk,
                                                                store: account.store, relays: RelayPool())
                    account.publishStatus = "Directory: \(r.directory) relays · Keys: \(r.prekeys) relays"
                    if r.prekeys > 0 { account.space.defaults.set(TrustedClock.now, forKey: "coura.prekeysAt") }
                } catch let e {
                    account.publishStatus = "Publishing failed: \(e)"
                }
                LinkEngine.shared.store = account.store
                GroupJoin.shared.groups = groups
                GroupJoin.shared.account = account
                Notifier.shared.requestPermission()
                if account.space.isDisplayed { configureEngines(id: id, pub: pub, sk: sk) }
                while !Task.isCancelled {
                    // My keys expire after 24 h on relays (Android refreshPrekeysIfStale): out again once
                    // older than 12 h, also after days suspended in the background.
                    if TrustedClock.now - account.space.defaults.double(forKey: "coura.prekeysAt") > 12 * 3600,
                       Date().timeIntervalSince(prekeysTriedAt[account.space.id] ?? .distantPast) > 600 {
                        prekeysTriedAt[account.space.id] = Date()
                        if let r = try? await Publisher.publishIdentity(couraId: id, pubkeyHex: pub, privkey: sk, store: account.store, relays: RelayPool()),
                           r.prekeys > 0 {
                            account.space.defaults.set(TrustedClock.now, forKey: "coura.prekeysAt")
                        }
                    }
                    inbox.groupMembers = groups.memberSets
                    inbox.groupOut = groups.outSets
                    inbox.blocked = Set(BlockList.shared.contacts.keys)
                    let inboxRelays = RelayPool()
                    inboxRelays.authSigner = RelayPool.authSigner(pub: pub, sk: sk)
                    // The relays only a group of mine uses: read as well (Android refreshGroupRelays).
                    let groupOnly = Set(groups.groups.compactMap { groups.relayTargets($0.id) }.flatMap { $0 }).subtracting(RelaySettings.active)
                    let groupRelays = groupOnly.isEmpty ? nil : RelayPool(relays: groupOnly.sorted())
                    groupRelays?.authSigner = inboxRelays.authSigner
                    await inbox.refresh(myId: id, myPubkeyHex: pub, privkey: sk, store: account.store, relays: inboxRelays, extra: groupRelays)
                    // Link conversations: their own channels; a new one shows under the declared name.
                    inbox.absorb(await LinkEngine.shared.poll())
                    // A link contact changed the name it shows me: the conversation follows unless I
                    // renamed it myself; a permanent line says so (never a notification).
                    for (cid, old, new) in LinkEngine.shared.takeNameChanges() {
                        if let conv = chats.conversation(cid) {
                            if conv.name == old || conv.name == String(localized: "Contact", bundle: AppLanguage.bundle)
                                || conv.name == String(localized: "Link contact", bundle: AppLanguage.bundle) { chats.saveContact(id: cid, name: new) }
                            chats.addNotice(String(localized: "This contact changed their display name.", bundle: AppLanguage.bundle), peer: cid, preview: true)
                        }
                    }
                    for c in LinkEngine.shared.takeEstablished() {
                        let isNew = chats.conversation(c.id)?.messages.isEmpty ?? true
                        chats.saveContact(id: c.id, name: c.declaredName.isEmpty ? String(localized: "Link contact", bundle: AppLanguage.bundle) : c.declaredName)
                        // A real line, which is also its preview: the conversation shows in the list
                        // right away (Android insertLinkSystemMessage "🔗 Connected").
                        if isNew { chats.addNotice(String(localized: "🔗 Connected", bundle: AppLanguage.bundle), peer: c.id, preview: true) }
                        NotificationCenter.default.post(name: .linkEstablished, object: c.id)
                        // "🔗 Connected with …" (Android link_connected_with).
                        let who = c.declaredName.isEmpty ? String(localized: "a new contact", bundle: AppLanguage.bundle) : c.declaredName
                        if account.space.isDisplayed { Toast.shared.show(String(format: String(localized: "🔗 Connected with %@", bundle: AppLanguage.bundle), who)) }
                    }
                    // Deleted for everyone by its author before it got here, in this batch or one
                    // before (Android rememberEarlyDeletion / deletedWhileCatchingUp): never shown nor
                    // notified. Kept across restarts, as Android keeps them in its database.
                    let deletionKeys = (pendingControls.map { $0.0 } + inbox.controls).compactMap { c -> String? in
                        switch c.type {
                        case "deleted": return (c.body["id"] as? String).map { c.from + "|" + $0 }
                        case "group_msg_deleted": return (c.body["deletedMsgId"] as? String).map { c.from + "|" + $0 }
                        default: return nil
                        }
                    }
                    let earlyKey = "coura.earlyDeletions"
                    var kept = account.space.defaults.stringArray(forKey: earlyKey) ?? []
                    let fresh = deletionKeys.filter { !kept.contains($0) }
                    if !fresh.isEmpty { kept = Array((kept + fresh).suffix(1000)); account.space.defaults.set(kept, forKey: earlyKey) }
                    let deletedEarly = Set(kept)
                    for m in inbox.messages {
                        if deletedEarly.contains(m.from + "|" + m.id) { continue }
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
                        if let deadline, deadline <= Int64(TrustedClock.now * 1000) { continue }
                        if chats.add(.init(id: m.id, text: m.text, ts: m.ts, sent: false, status: "delivered", replyTo: m.replyTo, expiresAt: deadline, file: m.file, poll: m.poll, preview: m.preview, keyed: m.keyed, keyedFileUrl: m.keyedFileUrl, allowReceipts: inbox.allowsReceipts(m.id) ? true : nil), peer: m.from) {
                            if let f = m.file { MediaDownloads.autoDownload(f, message: m.id, peer: m.from, chats: chats) }
                            if let c = chats.conversation(m.from) {
                                // As Android: a keyed message is only "New message", a COURA link a readable label.
                                let body = m.keyed != nil ? String(localized: "New message", bundle: AppLanguage.bundle)
                                    : m.file.map { Notifier.shared.fileText($0) }
                                    ?? chats.message(m.id, peer: m.from).map { ChatStore.Conversation.preview($0) } ?? LongText.displayText(m.text)
                                Notifier.shared.message(conversation: m.from, sender: c.name, text: LongText.displayText(body), muted: c.isMuted, messageId: m.id, expiresAt: deadline, lineKey: m.file?.gridId)
                            }
                            let receipt = jsonString(["isDeliveryReceipt": true, "messageId": m.id])
                            let store = account.store
                            // Offline: kept and sent at the next pass (Android queued receipts).
                            let to = m.from
                            Task { @MainActor in
                                await ReceiptGate.shared.enter()
                                let ok = (try? await Messenger.sendText(receipt, to: to, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool())) != nil
                                await ReceiptGate.shared.leave()
                                if !ok { Outbox.queue(receipt, to: to) }
                            }
                        }
                    }
                    // Lost sessions: ask for a new one, or start one when asked.
                    let sessions = inbox.takeSessionEvents()
                    for u in sessions.unreadable { SessionReset.unreadable(from: u.from, messageId: u.id, ts: u.ts, account: account, chats: chats) }
                    for peer in Set(sessions.requests) { Task { await SessionReset.handle(from: peer, account: account, chats: chats, groups: groups) } }
                    let commands = inbox.takeEnvelopeCommands()
                    for peer in commands.cleared { chats.clear(peer) }
                    for u in commands.groupUpdates where groups.group(u.groupId)?.isAdmin(u.from) == true {
                        groups.setInfo(name: u.name, description: u.description, group: u.groupId)
                    }
                    // Remote destruction: never a command older than this account on this phone
                    // (it stays on the relays for 30 days), and each one only once.
                    let floorKey = "coura.wipeFloor." + id
                    if AccountSpace.current.defaults.object(forKey: floorKey) == nil {
                        AccountSpace.current.defaults.set(Int64(TrustedClock.now * 1000), forKey: floorKey)
                    }
                    let floor = (AccountSpace.current.defaults.object(forKey: floorKey) as? NSNumber)?.int64Value ?? .max
                    if let ts = commands.wipes.first(where: { $0 > floor && !AccountSpace.current.defaults.bool(forKey: "coura.wipeDone.\($0)") }) {
                        AccountSpace.current.defaults.set(true, forKey: "coura.wipeDone.\(ts)")
                        AccountSpace.current.defaults.removeObject(forKey: floorKey)
                        wipeEverything(account: account, chats: chats, groups: groups)
                        return
                    }
                    // Recovered on another device since it came here: it leaves this one.
                    if await ActiveDevice.sync(account: account, chats: chats, groups: groups, floor: floor) { return }
                    // The account's channels kept on the relays, and read back after a recovery (§9).
                    await ChannelBackup.tick(account: account)
                    // Instructions; one whose message is not here yet waits for it (this side was
                    // offline), a few rounds at most.
                    pendingControls = (pendingControls + inbox.takeControls().map { ($0, 0) }).compactMap { c, tries in
                        apply(c) || tries >= 12 ? nil : (c, tries + 1)
                    }
                    // Added to a group: Privacy → Groups (default "My contacts", a saved contact);
                    // updates of a group I am in always apply.
                    // A group I left stays gone; one refused by the setting is answered (or, asked for after a
                    // recovery, offered back: GroupRecovery).
                    let meG = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
                    let rejoined = GroupRecovery.shared.takeJoined()
                    for g in rejoined + inbox.takeGroupInvites() {
                        let isRejoin = rejoined.contains { $0.id == g.id }
                        let asked = GroupJoin.shared.pending.contains(g.id)
                        if asked || isRejoin { groups.unGone(g.id) }
                        if groups.isGone(g.id) {
                            // A group I left, added to again: refused, so its administrator takes me off
                            // the roster (Android TYPE_LEFT_GROUP_REJECTED). Once per group and session.
                            let leftKey = "coura.leftAnswered"
                            let answered = account.space.defaults.stringArray(forKey: leftKey) ?? []
                            if !answered.contains(g.id + "|" + g.from), leftRejected.insert(account.space.id + "|" + g.id).inserted {
                                account.space.defaults.set(Array((answered + [g.id + "|" + g.from]).suffix(2000)), forKey: leftKey)
                                let reply: [String: Any] = ["type": "group-left-rejected", "from": id, "to": g.from, "groupId": g.id,
                                                            "ts": Int64(TrustedClock.now * 1000), "id": UUID().uuidString.lowercased()]
                                let to = g.from
                                Task { _ = try? await Messenger.sendPayload(reply, to: to, myPubkeyHex: pub, privkey: sk, relays: RelayPool()) }
                            }
                            continue
                        }
                        guard isRejoin || asked || groups.group(g.id) != nil || {
                            switch PrivacyPrefs.groupPrivacy {
                            case "everyone": return true
                            case "nobody": return false
                            default: return chats.conversation(g.from).map { $0.name != $0.id } ?? false
                            }
                        }() else {
                            if groups.group(g.id) == nil { GroupRecovery.shared.refused(g, me: meG) }
                            continue
                        }
                        let existing = groups.group(g.id)
                        let isNew = existing == nil
                        // Already in it: only an administrator's word changes the group; the main
                        // one's alone changes its administrators, description and relays, and an
                        // older info than the last applied never does (Android handleGroupCreatedNotif).
                        let alreadyMember = existing?.members.contains(id) ?? false
                        if let existing, alreadyMember, !existing.isAdmin(g.from) { continue }
                        let infoTsKey = "coura.groupInfoTs." + g.id
                        let lastInfoTs = (account.space.defaults.object(forKey: infoTsKey) as? NSNumber)?.int64Value ?? 0
                        let fromMain = (existing == nil || !alreadyMember || g.from == existing?.adminId) && g.ts >= lastInfoTs
                        if fromMain { account.space.defaults.set(NSNumber(value: g.ts), forKey: infoTsKey) }
                        // A group I asked to join: open it once its info arrives.
                        if GroupJoin.shared.pending.contains(g.id) {
                            GroupJoin.shared.donePending(g.id)
                            if GroupJoin.shared.waiting?.groupId == g.id { GroupJoin.shared.waiting = nil; CallLinkSignals.shared.openChat = g.id }
                        }
                        groups.upsert(id: g.id, name: g.name, adminId: fromMain ? g.adminId : existing?.adminId ?? g.adminId, members: g.members,
                                      description: fromMain ? g.description : existing?.description ?? g.description)
                        if fromMain, let r = g.relays { groups.setRelays(r, group: g.id) }
                        // The administrators come only from the main one.
                        if fromMain {
                            let before = Set(groups.group(g.id)?.admins ?? [])
                            let after = g.admins.filter { g.members.contains($0) }
                            groups.setAdmins(after, group: g.id)
                            // Administrators named or removed by the main one: a visible trace (Android).
                            if !isNew {
                                for m in Set(after).subtracting(before) {
                                    groups.addNotice(m == id ? String(localized: "You are now an admin", bundle: AppLanguage.bundle)
                                                     : String(format: String(localized: "%@ is now an admin", bundle: AppLanguage.bundle), chats.conversation(m)?.name ?? m), group: g.id)
                                }
                                for m in before.subtracting(after) {
                                    groups.addNotice(m == id ? String(localized: "You are no longer an admin", bundle: AppLanguage.bundle)
                                                     : String(format: String(localized: "%@ is no longer an admin", bundle: AppLanguage.bundle), chats.conversation(m)?.name ?? m), group: g.id)
                                }
                            }
                        }
                        // The first notice of a group: the line Android shows, "X added you to the group".
                        if isNew { GroupRecovery.accepted(g, me: meG) }
                        if isNew && !isRejoin {
                            let who = chats.conversation(g.from).map { $0.name } ?? g.from
                            groups.add(.init(id: "sys-" + g.id, senderId: "", text: String(localized: "\(who) added you to the group", bundle: AppLanguage.bundle),
                                             ts: Int64(TrustedClock.now * 1000), sent: false, status: "read"),
                                       group: g.id, countsUnread: false)
                        }
                    }
                    let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
                    GroupRecovery.shared.tick(inbox: inbox, groups: groups, me: me)
                    LongTexts.shared.register(chats: chats, groups: groups)
                    // A contact's security code changed: a lasting line in the conversation.
                    for peer in SafetyPin.takeChanged() where chats.conversation(peer) != nil {
                        let name = chats.conversation(peer).map { $0.name } ?? peer
                        chats.addNotice(String(format: String(localized: "Your security code with %@ has changed. This happens after a reinstall or an account recovery. If in doubt, verify it again with them.", bundle: AppLanguage.bundle), name), peer: peer)
                    }
                    Drafts.shared.purge()
                    Outbox.retry(account: account, chats: chats, groups: groups)
                    GroupMessenger.retryOnboarding(groups: groups, me: me)
                    FileTransfer.retryPendingDeletes(accountSk: sk)
                    // Groups I run follow my relay setting; their members are told (Android followOwnRelays).
                    let own = GroupStore.ownRelays
                    for g in groups.groups where g.adminId == id && g.removedMe != true && Set(g.relays ?? []) != Set(own) {
                        groups.setRelays(own, group: g.id)
                        guard let moved = groups.group(g.id) else { continue }
                        for m in moved.members where m != id { Task { await GroupMessenger.sendInfo(moved, to: m, me: me) } }
                    }
                    // Messages of a group not known yet wait for its info (asked by GroupRecovery.tick).
                    for m in GroupRecovery.shared.takeReady(groups) + inbox.takeGroupMessages() {
                        guard let g = groups.group(m.groupId) else {
                            if !groups.isGone(m.groupId) { GroupRecovery.shared.park(m) }
                            continue
                        }
                        // "Only administrators can send": a member's message is not taken (Android
                        // handleGroupMessagePayload; receipts and notices travel apart).
                        if g.onlyAdmins == true && !g.isAdmin(m.senderId) { continue }
                        // A disappearing message already past its end is dropped on arrival.
                        if let end = m.expiresAt, end <= Int64(TrustedClock.now * 1000) { continue }
                        if deletedEarly.contains(m.senderId + "|" + m.id) { continue }
                        groups.add(.init(id: m.id, senderId: m.senderId, text: m.text, ts: m.ts, sent: false, status: "delivered", replyTo: m.replyTo, poll: m.poll, file: m.file, preview: m.preview, expiresAt: m.expiresAt, mentions: m.mentions),
                                   group: m.groupId)
                        // Mentioned (me, or everyone): the "@" by the group until it is opened.
                        let mentionsMe = (m.mentions ?? []).contains { $0["id"] == id || $0["id"] == mentionEveryoneId }
                        if mentionsMe { MentionFlags.shared.set(m.groupId) }
                        let sender = chats.conversation(m.senderId).map { $0.name } ?? m.senderId
                        let gBody = PollSpec.parse(json: m.poll).map { "📊 " + $0.question } ?? m.file.map { Notifier.shared.fileText($0) } ?? ChatStore.Conversation.linkLabel(m.text) ?? LongText.displayText(m.text)
                        Notifier.shared.message(conversation: m.groupId, sender: sender,
                                                text: mentionsMe ? "📣 " + String(localized: "New mention", bundle: AppLanguage.bundle) + "\n" + gBody : gBody,
                                                groupName: g.name, muted: g.isMuted, messageId: m.id, expiresAt: m.expiresAt, lineKey: m.file?.gridId)
                        if let f = m.file {
                            MediaDownloads.autoDownload(f, message: m.id, group: m.groupId, groups: groups)
                        }
                        let members = g.members
                        Task { await ReceiptGate.shared.enter(); await GroupMessenger.sendDeliveryReceipt(for: m.id, groupId: m.groupId, members: members, me: me, relays: RelayPool()); await ReceiptGate.shared.leave() }
                    }
                    for (gid, mid) in inbox.takeGroupDelivered() where groups.group(gid)?.messages.contains(where: { $0.id == mid && $0.sent && $0.status != "seen" }) == true {
                        groups.setStatus("delivered", message: mid, group: gid)
                    }
                    for (gid, member) in inbox.takeMembersLeft() { GroupRecovery.memberLeft(member, group: gid, groups: groups, chats: chats, account: account) }
                    for (gid, mid) in inbox.takeGroupOpened() { groups.setOpened(mid, group: gid) }
                    for c in inbox.takeGroupCommands() where !GroupRecovery.handle(c.type, from: c.from, payload: c.payload, groups: groups, chats: chats, account: account) { GroupAdmin.apply(c.type, from: c.from, payload: c.payload, groups: groups, chats: chats, account: account) }
                    // Profile photos, and group photos from the group's administrator only.
                    let photoNotices = inbox.takePhotos()
                    let groupPhotoNotices = photoNotices.groups.filter { groups.group($0.groupId)?.isAdmin($0.from) == true }
                    if !photoNotices.contacts.isEmpty || !groupPhotoNotices.isEmpty {
                        Task {
                            for p in photoNotices.contacts { await ProfilePhotos.shared.received(from: p.from, text: p.text, ts: p.ts) }
                            for p in groupPhotoNotices { await ProfilePhotos.shared.receivedGroup(p.groupId, text: p.text, ts: p.ts) }
                        }
                    }
                    // Added by the administrator: the roster grows, the new member gets my sender key,
                    // and the "joined" line shows (Android isMemberJoined).
                    for j in inbox.takeMembersJoined() where groups.group(j.groupId)?.isAdmin(j.by) == true {
                        guard groups.group(j.groupId)?.members.contains(j.member) == false else { continue }
                        groups.addMembers([j.member], group: j.groupId)
                        let who = chats.conversation(j.member).map { $0.name } ?? j.member
                        groups.addNotice(String(localized: "\(who) joined the group", bundle: AppLanguage.bundle), group: j.groupId)
                        if let dist = try? SignalLock.run({ try couraLsGroupDistribution(store: account.store, ns: Publisher.ns, me: id, groupId: j.groupId) }) {
                            let member = j.member, gid = j.groupId
                            Task { await GroupMessenger.sendKey(dist, groupId: gid, to: member, me: me, relays: RelayPool()) }
                        }
                    }
                    for mid in inbox.delivered {
                        for c in chats.conversations where c.messages.contains(where: { $0.id == mid && $0.status != "delivered" && $0.status != "seen" }) {
                            chats.setStatus("delivered", message: mid, peer: c.id)
                        }
                    }
                    // A link preview completed after its text: only on that sender's own message.
                    for u in inbox.takePreviewUpdates() {
                        if chats.message(u.target, peer: u.from)?.sent == false { chats.setPreview(u.preview, message: u.target, peer: u.from) }
                        else if let g = groups.groups.first(where: { $0.messages.contains { $0.id == u.target && $0.senderId == u.from && !$0.sent } }) {
                            groups.setPreview(u.preview, message: u.target, group: g.id)
                        }
                    }
                    // Read by the peer: the "seen" ticks (Android isReadReceipt).
                    for mid in inbox.takeSeen() {
                        for c in chats.conversations where c.messages.contains(where: { $0.id == mid && $0.sent }) {
                            chats.setStatus("seen", message: mid, peer: c.id)
                        }
                    }
                    for (gid, ids) in inbox.takeGroupSeen() {
                        for mid in ids where groups.group(gid)?.messages.contains(where: { $0.id == mid && $0.sent }) == true {
                            groups.setStatus("seen", message: mid, group: gid)
                        }
                    }
                    // Call signals; during a call the relays are read more often.
                    for s in inbox.takeCallSignals() {
                        // The account not on screen: "Incoming call" names it; its call waits for the switch.
                        guard account.space.isDisplayed else { accounts.backgroundCallSignal(account.space, from: s.from, payload: s.payload); continue }
                        let t = s.payload["type"] as? String ?? ""
                        if t.hasPrefix("group-") { GroupCallEngine.shared.handle(from: s.from, payload: s.payload) }
                        else if t.hasPrefix("call-link-") { CallLinkSignals.shared.handle(from: s.from, payload: s.payload) }
                        else { CallEngine.shared.handle(from: s.from, payload: s.payload) }
                    }
                    chats.sweepExpired()
                    groups.sweepExpired()
                    CallLog.shared.sweepExpired()
                    // Channels: read again every minute or so (Android keeps a live subscription).
                    // A photo change that could not reach everyone: tried again every few minutes.
                    if Int(TrustedClock.now) % 300 < 6 {
                        await ProfilePhotos.shared.retryPending(account: account, chats: chats, groups: groups)
                    }
                    if Int(TrustedClock.now) % 60 < 6 {
                        // The servers' time (TrustedClock): one request only while fewer than three answered lately.
                        if account.space.isDisplayed && TrustedClock.needsSync() { await TrustedClock.sync(relays: RelaySettings.active) }
                        ChannelStore.shared.sweepRooms()
                        for c in ChannelStore.shared.channels {
                            // My own channels: the readers who joined get their welcome; a room's
                            // messages are read by everyone, its creator included.
                            if ChannelCreator.isMine(c.id) { await ChannelCreator.followOwnRelays(c.id); await ChannelCreator.republishOwnLinks(c.id); await ChannelCreator.admit(c.id); if !c.isRoom { await ChannelInbox.sync(c.id); await AdminLinks.adopt(c.id); await ChannelViews.count(c.id) } }
                            if !ChannelCreator.isMine(c.id) || c.isRoom { await ChannelEngine.sync(c.id) }
                        }
                    }
                    try? await Task.sleep(nanoseconds: CallSession.shared.active || GroupCallEngine.shared.active ? 1_500_000_000 : 5_000_000_000)
                }
            } }
    }

    // The call screens (one for the phone) work for the account on screen.
    private func configureEngines(id: String, pub: String, sk: Data) {
        CallEngine.shared.identity = (id, pub, sk, account.store)
        CallEngine.shared.isContact = { [chats] peer in chats.conversation(peer).map { $0.name != $0.id } ?? false }
        GroupCallEngine.shared.identity = (id, pub, sk)
        GroupCallEngine.shared.store = account.store
        GroupCallEngine.shared.isContact = CallEngine.shared.isContact
        GroupCallEngine.shared.nameOf = { [chats] peer in chats.conversation(peer)?.name ?? peer }
        GroupCallEngine.shared.groupName = { [groups] gid in groups.group(gid)?.name }
        // A locked chat's call: never rings; a "Missed call" line and a bare notification (Android
        // onSilentMissedCall).
        CallEngine.shared.onLockedCall = { [chats] peer in
            chats.addNotice(String(localized: "Missed call", bundle: AppLanguage.bundle), peer: peer, preview: true)
            Notifier.shared.lockedNotice("call-" + peer)
        }
        GroupCallEngine.shared.onLockedCall = { [groups] gid in
            groups.addNotice(String(localized: "Missed group call", bundle: AppLanguage.bundle), group: gid)
            Notifier.shared.lockedNotice("gcall-" + gid)
        }
        let links = CallLinks.shared
        GroupCallEngine.shared.members = { [groups] gid in
            groups.group(gid)?.members ?? links.link(gid).map { $0.members ?? [$0.hostId ?? id] } ?? []
        }
    }
}
