import SwiftUI
import OSLog
import UserNotifications

// What the debug log shows and may send (Android DebugLog): the device in a few lines, then this
// app's own log since it last started. Everything that could point to a person is masked before it
// is even shown: COURA IDs, keys and other long codes, message and contact ids, addresses, and the
// names this account knows (contacts, groups, channels, its own).
enum DebugLog {
    private static let maxLines = 1500
    private static let noise = ["Duplicate EVENT ignored", "] EVENT received on ", "] REQ sent on ", "] EOSE ", "] OK wss://", "] CLOSE sent for "]

    @MainActor
    static func build(names: [String]) async -> [String] {
        let info = await sysInfo()
        let names = names.filter { $0.count >= 2 }.sorted { $0.count > $1.count }
        return await Task.detached {
            (info + ["", "=========== LOG ==========="] + log()).map { redact($0, names: names) }
        }.value
    }

    @MainActor
    private static func sysInfo() async -> [String] {
        func row(_ k: String, _ v: Any) -> String { k.padding(toLength: 18, withPad: " ", startingAt: 0) + ": " + "\(v)" }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        var u = utsname()
        uname(&u)
        let model = withUnsafeBytes(of: &u.machine) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
        let screen = UIScreen.main.nativeBounds.size
        let notif = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return [
            "=========== SYSINFO ===========",
            row("Time", f.string(from: Date())),
            row("COURA", version),
            row("iOS", UIDevice.current.systemVersion),
            row("Model", model),
            row("Screen", "\(Int(screen.width))x\(Int(screen.height)) (\(UIScreen.main.nativeScale)x)"),
            row("Memory", "\(ProcessInfo.processInfo.physicalMemory / 1_048_576)M"),
            row("Locale", Locale.current.identifier),
            row("Airplane mode", AppSettings.airplaneOn ? "on" : "off"),
            row("Notifications", notif == .authorized ? "on" : "off"),
            row("Accounts", 1),
        ]
    }

    // This process's own entries since it started, routine network chatter left out, identical
    // lines in a row (time aside) folded into one with "(×N)".
    private static func log() -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
              let entries = try? store.getEntries() else { return [] }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        var out: [String] = []
        var last: String?
        var count = 0
        func flush() { if count > 1, !out.isEmpty { out[out.count - 1] += "  (×\(count))" } }
        for case let e as OSLogEntryLog in entries {
            let tag = e.category.isEmpty ? (e.subsystem.isEmpty ? "app" : e.subsystem) : e.category
            // COURA's own lines (clog) already carry their [TAG].
            let body = e.subsystem == "org.courachat.coura" ? e.composedMessage : "[" + tag + "] " + e.composedMessage
            if noise.contains(where: { body.contains($0) }) { continue }
            if body == last { count += 1; continue }
            flush()
            out.append(f.string(from: e.date) + " " + body)
            last = body
            count = 1
        }
        flush()
        return Array(out.suffix(maxLines))
    }

    private static let patterns: [(NSRegularExpression, String)] = [
        (#"\b[A-Z0-9]{3}-[A-Z0-9]{3}-[A-Z0-9]{3}\b"#, "[ID]"),
        (#"LNK-[A-Za-z0-9_-]+"#, "LNK-[id]"),
        (#"\b(npub|nsec|nprofile|nevent|note|naddr)1[0-9a-z]{10,}\b"#, "[key]"),
        (#"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#, "[id]"),
        (#"\b[0-9a-fA-F]{16,}\b"#, "[hex]"),
        (#"[A-Za-z0-9+/_=-]{32,}"#, "[…]"),
        (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "[email]"),
        (#"(content|file)://\S+"#, "$1://[…]"),
        (#"(https?|wss?)://([^/\s]+)\S*"#, "$1://$2/[…]"),
    ].compactMap { p, by in (try? NSRegularExpression(pattern: p)).map { ($0, by) } }

    static func redact(_ line: String, names: [String]) -> String {
        var s = line
        for (re, by) in patterns {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: by)
        }
        for n in names { s = s.replacingOccurrences(of: n, with: "[name]", options: .caseInsensitive) }
        return s
    }
}

// Help → Debug log (Android DebugLogScreen): the masked log, a search field, and "Send", which
// passes it, encrypted, to the team in the official channel's private messages.
struct DebugLogView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String]?
    @State private var query = ""
    @State private var sending = false

    private var shown: [String] {
        let all = lines ?? []
        return query.trimmingCharacters(in: .whitespaces).isEmpty ? all : all.filter { $0.localizedCaseInsensitiveContains(query) }
    }
    // Only the app's own log counts for "nothing yet" (the device lines are always there).
    private var empty: Bool {
        guard let lines else { return false }
        return lines.drop { !$0.hasPrefix("=========== LOG") }.dropFirst().allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("Debug log").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
            Text("Your ID, your keys and names are removed from this log before it is even shown. “Send” passes this log, encrypted, to the team, in the official channel's private messages. Nothing leaves without your consent.")
                .font(roboto(13)).foregroundStyle(Palette.textWhite).lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color(hex: 0xF59E0B, alpha: 0.2))
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 16)).foregroundStyle(Palette.textMuted)
                ZStack(alignment: .leading) {
                    if query.isEmpty { Text("Search the log").font(roboto(15)).foregroundStyle(Palette.settingsSubText) }
                    TextField("", text: $query).font(roboto(14)).foregroundStyle(Palette.textWhite)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.bgDark2))
            .padding(.horizontal, 12).padding(.vertical, 8)
            ZStack {
                if lines == nil {
                    ProgressView().tint(Palette.appAccent)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if empty {
                                Text("Nothing in the log yet. Reproduce the problem, then come back here.")
                                    .font(roboto(13)).foregroundStyle(Palette.textMuted).padding(8)
                            }
                            ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Palette.textWhite.opacity(0.85))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if OfficialChannel.channelId != nil {
                Button(action: send) {
                    Group {
                        if sending { ProgressView().tint(.white) } else { Text("Send").font(roboto(15, .semibold)) }
                    }
                    .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 48)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent.opacity(lines == nil || sending ? 0.5 : 1)))
                }
                .disabled(lines == nil || sending)
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task {
            var names = chats.conversations.filter { $0.name != $0.id }.map(\.name)
            names += groups.groups.map(\.name)
            names += ChannelStore.shared.channels.map(\.name)
            names.append(account.displayName)
            lines = await DebugLog.build(names: names)
        }
    }

    private func send() {
        guard let all = lines, let id = OfficialChannel.channelId, let sk = account.privateKey() else { return }
        sending = true
        Task {
            defer { sending = false }
            // Joins the official channel meanwhile if needed, as "Write to the team" does.
            if ChannelStore.shared.channel(id) == nil, await ChannelEngine.join(OfficialChannel.link, accountSk: sk) != nil {
                Toast.shared.show("Can't reach the team right now. Check your connection and try again."); return
            }
            if ChannelStore.shared.channel(id)?.joinState != "member" { await ChannelEngine.sync(id) }
            guard ChannelStore.shared.channel(id)?.joinState == "member" else {
                Toast.shared.show("The team's channel is temporarily unavailable. Try again later."); return
            }
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmm"
            let name = "coura-debug-" + f.string(from: Date()) + ".txt"
            let data = Data(all.joined(separator: "\n").utf8)
            guard let sealed = try? FileTransfer.seal(data), let url = await FileTransfer.upload(sealed.body, accountSk: sk) else {
                Toast.shared.show("Can't reach the team right now. Check your connection and try again."); return
            }
            let ref: [String: Any] = ["type": "file", "url": url, "key": sealed.key.base64EncodedString(), "name": name,
                                      "mime": "text/plain", "size": data.count]
            if await ChannelDms.send(id, text: "", files: [ref]) {
                Toast.shared.show("✓ Log sent to the team")
                dismiss()
            } else {
                Toast.shared.show("Can't reach the team right now. Check your connection and try again.")
            }
        }
    }
}
