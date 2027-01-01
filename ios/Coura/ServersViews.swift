import SwiftUI
import Network

// Which relays COURA uses, as Android's NostrRelayManager: the built-in ones (each can be turned
// off with a long press), the user's own (up to 4), and whether the built-in ones are used at all.
// Never left with no relay.
enum RelaySettings {
    struct Custom: Codable, Equatable { var address: String; var name: String; var active: Bool; var username: String? = nil; var credential: String? = nil }
    private static let useKey = "coura.relays.useDefaults", disabledKey = "coura.relays.disabled", customKey = "coura.relays.custom"
    static let maxOwn = 4
    static var allKeys: [String] { [useKey, disabledKey, customKey] }

    static var useDefaults: Bool { AccountSpace.current.defaults.object(forKey: useKey) as? Bool ?? true }
    static var disabled: Set<String> { Set(AccountSpace.current.defaults.stringArray(forKey: disabledKey) ?? []) }
    static var custom: [Custom] {
        guard let d = AccountSpace.current.defaults.data(forKey: customKey) else { return [] }
        return (try? JSONDecoder().decode([Custom].self, from: d)) ?? []
    }
    static var enabledDefaults: [String] { RelayPool.defaultRelays.filter { !disabled.contains($0) } }

    // What every connection uses.
    static var active: [String] {
        let list = (useDefaults ? enabledDefaults : []) + custom.filter(\.active).map(\.address)
        return list.isEmpty ? RelayPool.defaultRelays : Array(NSOrderedSet(array: list)) as! [String]
    }

    private static func saveCustom(_ list: [Custom]) {
        AccountSpace.current.defaults.set(try? JSONEncoder().encode(list), forKey: customKey)
    }

    // false when refused (it would leave no relay at all).
    static func setUseDefaults(_ on: Bool) -> Bool {
        if !on && !custom.contains(where: \.active) { return false }
        AccountSpace.current.defaults.set(on, forKey: useKey)
        return true
    }
    static func setDefault(_ url: String, enabled: Bool) -> Bool {
        if !enabled && !enabledDefaults.contains(where: { $0 != url }) && !custom.contains(where: \.active) { return false }
        var d = disabled
        if enabled { d.remove(url) } else { d.insert(url) }
        AccountSpace.current.defaults.set(Array(d), forKey: disabledKey)
        return true
    }
    private static func leavesNoRelay(_ address: String) -> Bool {
        guard let t = custom.first(where: { $0.address == address }), t.active else { return false }
        return !custom.contains { $0.active && $0.address != address } && enabledDefaults.isEmpty
    }
    static func add(_ address: String, name: String, active: Bool) {
        var list = custom
        guard !list.contains(where: { $0.address == address }) else { return }
        list.append(Custom(address: address, name: name, active: active))
        saveCustom(list)
    }
    static func setActive(_ address: String, _ on: Bool) -> Bool {
        if !on && leavesNoRelay(address) { return false }
        saveCustom(custom.map { $0.address == address ? Custom(address: $0.address, name: $0.name, active: on) : $0 })
        if !custom.contains(where: \.active) && !useDefaults { _ = setUseDefaults(true) }
        return true
    }
    static func remove(_ address: String) -> Bool {
        if leavesNoRelay(address) { return false }
        saveCustom(custom.filter { $0.address != address })
        if !custom.contains(where: \.active) && !useDefaults { _ = setUseDefaults(true) }
        return true
    }

    // A real TLS handshake with the relay's host (not an ICMP ping, which servers often block), in
    // ms; nil when it fails (Android pingHost).
    static func ping(_ url: String, timeout: TimeInterval = 2) async -> Int? {
        guard !Net.blocked, let comps = URLComponents(string: url), let host = comps.host else { return nil }
        let start = Date()
        // Under Tor the probe goes through Tor like everything else (a direct socket would reveal
        // which host is being probed): an HTTPS request over Net.session, timed to its first answer
        // — any HTTP answer means the TLS handshake (and its hostname check) went through.
        if TorService.enabled {
            var c = URLComponents()
            c.scheme = comps.scheme == "ws" ? "http" : "https"
            c.host = host
            c.port = comps.port
            guard let u = c.url else { return nil }
            var req = URLRequest(url: u, timeoutInterval: max(timeout, 10))
            req.httpMethod = "HEAD"
            guard (try? await Net.session.data(for: req)) != nil else { return nil }
            return Int(Date().timeIntervalSince(start) * 1000)
        }
        let port = NWEndpoint.Port(integerLiteral: NWEndpoint.Port.IntegerLiteralType(comps.port ?? 443))
        return await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tls)
            var done = false
            let finish: (Int?) -> Void = { v in
                guard !done else { return }
                done = true
                conn.cancel()
                cont.resume(returning: v)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(Int(Date().timeIntervalSince(start) * 1000))
                case .failed, .cancelled: finish(nil)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    // Reachable as a relay: a WebSocket that opens (Android testRelay). wss only (ws for .onion).
    static func test(_ url: String) async -> Bool {
        guard isValid(url), !Net.blocked, let u = URL(string: url) else { return false }
        let task = Net.session.webSocketTask(with: u)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        return await withTaskGroup(of: Bool.self) { g in
            g.addTask { (try? await task.sendPing()) != nil }
            g.addTask { try? await Task.sleep(nanoseconds: 6_000_000_000); return false }
            let r = await g.next() ?? false
            g.cancelAll()
            return r
        }
    }

    static func isValid(_ url: String) -> Bool {
        let u = url.lowercased()
        guard let host = URLComponents(string: u)?.host, !host.isEmpty else { return false }
        return u.hasPrefix("wss://") || (u.hasPrefix("ws://") && host.hasSuffix(".onion"))
    }
}

private extension URLSessionWebSocketTask {
    func sendPing() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            sendPing { error in if let error { c.resume(throwing: error) } else { c.resume() } }
        }
    }
}

// Green below 300 ms, orange up to 500, red beyond (Android latencyColor).
private func latencyColor(_ ms: Int) -> Color { ms < 300 ? Color(hex: 0x2fae4e) : ms < 500 ? Color(hex: 0xd29922) : Palette.danger }

// A server row: line icon, title (and the address under a name), the live ping or "Disabled",
// and the status mark (green check, or a spinner while unknown).
struct ServerRow: View {
    let title: String
    var middle: String? = nil
    let on: Bool
    let ping: Int??
    var body: some View {
        HStack(spacing: 20) {
            Image("coura_server").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(Palette.textMuted)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(roboto(17)).foregroundStyle(Palette.textWhite)
                if let middle { Text(middle).font(roboto(15)).foregroundStyle(Palette.settingsSubText) }
                if !on {
                    Text("Disabled").font(roboto(15)).foregroundStyle(Palette.textWhite.opacity(0.6))
                } else if case .some(.some(let ms)) = ping {
                    Text("\(ms) ms").font(roboto(15)).foregroundStyle(latencyColor(ms))
                } else {
                    Text("--").font(roboto(15)).foregroundStyle(Palette.textMuted)
                }
            }
            Spacer()
            if on {
                if case .some(.some) = ping {
                    Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 16, height: 16).background(Circle().fill(Color(hex: 0x2fae4e)))
                } else {
                    ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13).contentShape(Rectangle())
    }
}

// Network and servers → Messages (Android MessageServersScreen).
struct MessageServersView: View {
    @State private var adding = false
    @State private var useDefaults = RelaySettings.useDefaults
    @State private var disabled = RelaySettings.disabled
    @State private var custom = RelaySettings.custom
    @State private var pings: [String: Int?] = [:]
    @State private var pendingDefault: String?
    @State private var pendingRemoval: RelaySettings.Custom?

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Messages")
            ScrollView {
                VStack(spacing: 0) {
                    Text("Relays carry your messages, groups and channels, end-to-end encrypted. They cannot read them.")
                        .font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 32).padding(.top, 18)
                    InfoSectionTitle(text: "Built-in")
                    InfoCard {
                        ForEach(RelayPool.defaultRelays, id: \.self) { url in
                            let on = useDefaults && !disabled.contains(url)
                            ServerRow(title: String(url.dropFirst(6)), on: on, ping: pings[url])
                                .onLongPressGesture { if useDefaults { pendingDefault = url } }
                                .accessibilityIdentifier("relay-" + url)
                        }
                    }
                    InfoCard {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Use built-in relays").font(roboto(17)).foregroundStyle(Palette.textWhite)
                                if !useDefaults {
                                    Text("Only your relays are used. They carry your conversations and the groups and channels you create, whose members connect to them automatically. In conversations, your contacts must use your relays too, otherwise messages do not get through.")
                                        .font(roboto(13)).foregroundStyle(Color(hex: 0xd29922)).lineSpacing(3)
                                }
                                Text("Groups and channels you joined keep their creator’s relays: this setting never affects them.")
                                    .font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            CouraSwitch(isOn: Binding(get: { useDefaults }, set: { v in
                                if RelaySettings.setUseDefaults(v) { useDefaults = v } else { Toast.shared.show("⚠ First add a relay and turn it on") }
                            }))
                        }
                        .padding(.horizontal, 16).padding(.vertical, 14)
                    }
                    .padding(.top, 12)
                    InfoSectionTitle(text: "Yours")
                    InfoCard {
                        if custom.isEmpty {
                            Text("No relay added.").font(roboto(14)).foregroundStyle(Palette.textMuted)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 15)
                        }
                        ForEach(custom, id: \.address) { r in
                            let hasName = !r.name.isEmpty
                            ServerRow(title: hasName ? r.name : String(r.address.drop { $0 != "/" }.dropFirst(2)),
                                      middle: hasName ? String(r.address.drop { $0 != "/" }.dropFirst(2)) : nil,
                                      on: r.active, ping: pings[r.address])
                                .onTapGesture {
                                    if RelaySettings.setActive(r.address, !r.active) { refresh() } else { Toast.shared.show("Keep at least one relay on, or add your own.") }
                                }
                                .onLongPressGesture { pendingRemoval = r }
                        }
                        Rectangle().fill(Palette.border).frame(height: 0.5).padding(.leading, 58)
                        let full = custom.count >= RelaySettings.maxOwn
                        Button { adding = true } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 20) {
                                    Image(systemName: "plus").font(.system(size: 20, weight: .medium)).frame(width: 22, height: 22)
                                    Text("Add a relay").font(roboto(16, .medium))
                                    Spacer()
                                }
                                .foregroundStyle(full ? Palette.textMuted.opacity(0.5) : Palette.accentBlue)
                                if full {
                                    Text("Limit reached: \(RelaySettings.maxOwn) personal relays. Remove one to add another.")
                                        .font(roboto(15)).foregroundStyle(Palette.settingsSubText).padding(.leading, 42).padding(.top, 4)
                                }
                            }
                            .padding(.horizontal, 16).padding(.vertical, 15).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(full)
                        .accessibilityIdentifier("addRelay")
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear(perform: refresh)
        .navigationDestination(isPresented: $adding) { AddRelayView() }
        // The live ping of every relay in use, again every 5 s while the page is open.
        .task(id: RelaySettings.active) {
            while !Task.isCancelled {
                let targets = RelaySettings.active
                var results: [String: Int?] = [:]
                await withTaskGroup(of: (String, Int?).self) { g in
                    for t in targets { g.addTask { (t, await RelaySettings.ping(t)) } }
                    for await (t, v) in g { results[t] = v }
                }
                pings = results
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .overlay {
            if let url = pendingDefault {
                let wasOn = !disabled.contains(url)
                MaterialAlert(title: wasOn ? "Turn off this relay?" : "Turn this relay back on?",
                              confirm: wasOn ? "Turn off" : "Turn back on", confirmColor: wasOn ? Color(hex: 0xf85149) : Palette.accentBlue,
                              onDismiss: { pendingDefault = nil }, onConfirm: {
                                  pendingDefault = nil
                                  if RelaySettings.setDefault(url, enabled: !wasOn) {
                                      refresh()
                                      Toast.shared.show(wasOn ? "Relay turned off" : "Relay turned back on")
                                  } else {
                                      Toast.shared.show("Keep at least one relay on, or add your own.")
                                  }
                              }) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(String(url.dropFirst(6))).font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.7))
                        if wasOn { Text("You can turn it back on with a long press.").font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.7)) }
                    }
                }
            }
            if let r = pendingRemoval {
                MaterialAlert(title: "Remove this server?", confirm: "Remove", confirmColor: Color(hex: 0xf85149),
                              onDismiss: { pendingRemoval = nil }, onConfirm: {
                                  pendingRemoval = nil
                                  if RelaySettings.remove(r.address) { refresh(); Toast.shared.show("Relay removed") }
                                  else { Toast.shared.show("Keep at least one relay on, or add your own.") }
                              }) {
                    Text(r.name.isEmpty ? r.address : r.name).font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.7))
                }
            }
        }
    }

    private func refresh() {
        useDefaults = RelaySettings.useDefaults
        disabled = RelaySettings.disabled
        custom = RelaySettings.custom
    }
}

// "Add a relay" (Android AddServerScreen for relays): address, optional name, test, use it.
struct AddRelayView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var name = ""
    @State private var testing = false
    @State private var result: Bool?
    @State private var active = true
    @State private var adding = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Add a relay")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    label("Address")
                    field($address, "wss://my-relay.example.com").keyboardType(.URL).accessibilityIdentifier("relayAddress")
                    label("Name (optional)").padding(.top, 16)
                    field($name, "My relay")
                    Button(action: test) {
                        Text(LocalizedStringKey(testing ? "Testing…" : result == true ? "✓ Relay reachable" : result == false ? "⚠ Relay unreachable — try again" : "Test the relay"))
                            .font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .overlay(Capsule().stroke(Palette.border, lineWidth: 1))
                    }
                    .disabled(testing)
                    .padding(.top, 20)
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Use this relay").font(roboto(16)).foregroundStyle(Palette.textWhite)
                            Text("Conversations, and the groups and channels you create").font(roboto(15)).foregroundStyle(Palette.settingsSubText)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        CouraSwitch(isOn: $active)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 16).fill(scheme == .dark ? Palette.bgDark2 : .white))
                    .padding(.top, 20)
                    Text("In conversations, a custom relay only works if your contact accepts it too. For the groups and channels you create, members connect to it automatically.")
                        .font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3).padding(.horizontal, 12).padding(.top, 10)
                    Button(action: add) {
                        (adding ? Text("Adding…") : Text("Add")).font(roboto(14, .semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(Capsule().fill(Palette.appAccent))
                    }
                    .disabled(adding)
                    .padding(.top, 24)
                    .accessibilityIdentifier("relayAdd")
                }
                .padding(16)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    private func label(_ t: String) -> some View {
        Text(LocalizedStringKey(t)).font(roboto(13, .semibold)).foregroundStyle(Palette.textMuted).padding(.leading, 12).padding(.bottom, 6)
    }
    private func field(_ text: Binding<String>, _ hint: String) -> some View {
        TextField("", text: text, prompt: Text(LocalizedStringKey(hint)).foregroundColor(Palette.textWhite.opacity(0.35)))
            .font(roboto(16)).foregroundStyle(Palette.textWhite).tint(Palette.appAccent)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .padding(.horizontal, 16).frame(height: 56)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.border, lineWidth: 1))
    }
    private var cleaned: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func test() {
        guard !cleaned.isEmpty else { Toast.shared.show("⚠ Address required"); return }
        guard RelaySettings.isValid(cleaned) else { Toast.shared.show("⚠ Invalid address — must start with wss:// (or ws:// for a .onion address)"); return }
        testing = true; result = nil
        Task {
            let ok = await RelaySettings.test(cleaned)
            testing = false; result = ok
            Toast.shared.show(ok ? "✓ Relay reachable" : "⚠ Relay unreachable")
        }
    }

    private func add() {
        guard !cleaned.isEmpty else { Toast.shared.show("⚠ Address required"); return }
        guard RelaySettings.isValid(cleaned) else { Toast.shared.show("⚠ Invalid address — must start with wss:// (or ws:// for a .onion address)"); return }
        RelaySettings.add(cleaned, name: name.trimmingCharacters(in: .whitespaces), active: active)
        Toast.shared.show("✓ Server added")
        dismiss()
    }
}

// The same rules for the file and call servers (Android FileTransferManager defaults,
// IceServerConfig): built-in ones each switchable, the user's own, never none left.
struct ServerList {
    struct Custom: Codable, Equatable { var address: String; var name: String; var active: Bool; var username: String? = nil; var credential: String? = nil }
    let prefix: String
    let defaults: [String]
    let maxOwn: Int
    static let files = ServerList(prefix: "coura.files", defaults: [
        "https://blossom.primal.net/upload", "https://nostr.download/upload", "https://blossom.data.haus/upload",
        "https://files.sovbit.host/upload", "https://blossom.courachat.org/upload"], maxOwn: 3)
    static let calls = ServerList(prefix: "coura.calls", defaults: ["turn.courachat.org:3478", "turn2.courachat.org:3478"], maxOwn: 3)
    var keys: [String] { [prefix + ".useDefaults", prefix + ".disabled", prefix + ".custom"] }

    var useDefaults: Bool { AccountSpace.current.defaults.object(forKey: keys[0]) as? Bool ?? true }
    var disabled: Set<String> { Set(AccountSpace.current.defaults.stringArray(forKey: keys[1]) ?? []) }
    var custom: [Custom] {
        guard let d = AccountSpace.current.defaults.data(forKey: keys[2]) else { return [] }
        return (try? JSONDecoder().decode([Custom].self, from: d)) ?? []
    }
    var enabledDefaults: [String] { defaults.filter { !disabled.contains($0) } }
    var active: [String] { (useDefaults ? enabledDefaults : []) + custom.filter(\.active).map(\.address) }
    private func save(_ list: [Custom]) { AccountSpace.current.defaults.set(try? JSONEncoder().encode(list), forKey: keys[2]) }

    func setUseDefaults(_ on: Bool) -> Bool {
        if !on && !custom.contains(where: \.active) { return false }
        AccountSpace.current.defaults.set(on, forKey: keys[0]); return true
    }
    func setDefault(_ s: String, enabled: Bool) -> Bool {
        if !enabled && !enabledDefaults.contains(where: { $0 != s }) && !custom.contains(where: \.active) { return false }
        var d = disabled
        if enabled { d.remove(s) } else { d.insert(s) }
        AccountSpace.current.defaults.set(Array(d), forKey: keys[1]); return true
    }
    private func leavesNone(_ a: String) -> Bool {
        guard let t = custom.first(where: { $0.address == a }), t.active else { return false }
        return !custom.contains { $0.active && $0.address != a } && (enabledDefaults.isEmpty || !useDefaults)
    }
    func add(_ a: String, name: String, active: Bool, username: String? = nil, credential: String? = nil) {
        var l = custom
        guard !l.contains(where: { $0.address == a }) else { return }
        l.append(Custom(address: a, name: name, active: active, username: username, credential: credential)); save(l)
    }
    func setActive(_ a: String, _ on: Bool) -> Bool {
        if !on && leavesNone(a) { return false }
        save(custom.map { c in var n = c; if c.address == a { n.active = on }; return n })
        if !custom.contains(where: \.active) && !useDefaults { _ = setUseDefaults(true) }
        return true
    }
    func remove(_ a: String) -> Bool {
        if leavesNone(a) { return false }
        save(custom.filter { $0.address != a })
        if !custom.contains(where: \.active) && !useDefaults { _ = setUseDefaults(true) }
        return true
    }
}

// STUN Binding Request over UDP (RFC 5389): the reachability probe for STUN/TURN, the reply's
// magic cookie and transaction id checked (Android stunPing).
func stunPing(_ address: String, timeout: TimeInterval = 2) async -> Int? {
    // Never under Tor: calls are off there, and a UDP probe can't go through Tor's SOCKS port, so
    // it would reveal these addresses in clear.
    guard !Net.blocked, !TorService.enabled else { return nil }
    let parts = address.split(separator: ":")
    let host = String(parts.first ?? ""), port = UInt16(parts.count > 1 ? String(parts[1]) : "3478") ?? 3478
    var tid = [UInt8](repeating: 0, count: 12)
    _ = SecRandomCopyBytes(kSecRandomDefault, 12, &tid)
    let request = Data([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42] + tid)
    let start = Date()
    return await withCheckedContinuation { cont in
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        var done = false
        let finish: (Int?) -> Void = { v in
            guard !done else { return }
            done = true; conn.cancel(); cont.resume(returning: v)
        }
        conn.stateUpdateHandler = { state in
            if case .ready = state {
                conn.send(content: request, completion: .contentProcessed { _ in })
                conn.receiveMessage { data, _, _, _ in
                    guard let d = data, d.count >= 20, Array(d[4..<8]) == [0x21, 0x12, 0xA4, 0x42], Array(d[8..<20]) == tid else { finish(nil); return }
                    finish(Int(Date().timeIntervalSince(start) * 1000))
                }
            } else if case .failed = state { finish(nil) }
        }
        conn.start(queue: .global())
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
    }
}

// Network and servers → Files / Calls (Android FileServersScreen, CallServersScreen).
struct OtherServersView: View {
    enum Kind { case files, calls }
    let kind: Kind
    @State private var tick = 0
    @State private var pings: [String: Int?] = [:]
    @State private var pendingDefault: String?
    @State private var pendingRemoval: ServerList.Custom?
    @State private var adding = false
    private var list: ServerList { kind == .files ? .files : .calls }

    private func label(_ s: String) -> String {
        kind == .files ? (URLComponents(string: s)?.host ?? s) : s
    }

    var body: some View {
        let l = list
        let _ = tick
        VStack(spacing: 0) {
            PageHeader(title: kind == .files ? "Files" : "Calls")
            ScrollView {
                VStack(spacing: 0) {
                    Text(LocalizedStringKey(kind == .files ? "Your files are encrypted on your device before upload. The server only stores unreadable content."
                                        : "These servers help set up the direct audio/video connection with your contact. Each side uses its own, no agreement needed."))
                        .font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 32).padding(.top, 18)
                    InfoSectionTitle(text: "Built-in")
                    InfoCard {
                        ForEach(l.defaults, id: \.self) { s in
                            let on = l.useDefaults && !l.disabled.contains(s)
                            row(title: label(s), type: kind == .calls ? "STUN + TURN" : nil, on: on, ping: pings[s])
                                .onLongPressGesture { if l.useDefaults { pendingDefault = s } }
                        }
                    }
                    InfoCard {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Use built-in servers").font(roboto(17)).foregroundStyle(Palette.textWhite)
                                if !l.useDefaults {
                                    Text(LocalizedStringKey(kind == .files ? "Your uploads only go through your servers: if none responds, the upload fails. Received files are still downloaded from your contacts' servers."
                                                        : "Only your servers are used. If your TURN server is unreachable, calls may fail on some networks."))
                                        .font(roboto(13)).foregroundStyle(Color(hex: 0xd29922)).lineSpacing(3)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            CouraSwitch(isOn: Binding(get: { l.useDefaults }, set: { v in
                                if l.setUseDefaults(v) { tick += 1 }
                                else { Toast.shared.show(kind == .files ? "⚠ First add a file server" : "⚠ First add a TURN server: without it, calls fail on many mobile networks") }
                            }))
                        }
                        .padding(.horizontal, 16).padding(.vertical, 14)
                    }
                    .padding(.top, 12)
                    InfoSectionTitle(text: "Yours")
                    InfoCard {
                        if l.custom.isEmpty {
                            Text("No server added.").font(roboto(14)).foregroundStyle(Palette.textMuted)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 15)
                        }
                        ForEach(l.custom, id: \.address) { s in
                            row(title: s.name.isEmpty ? label(s.address) : s.name, middle: s.name.isEmpty ? nil : label(s.address),
                                type: kind == .calls ? s.name.uppercased() : nil, on: s.active, ping: pings[s.address])
                                .onTapGesture { if l.setActive(s.address, !s.active) { tick += 1 } else { Toast.shared.show("Keep at least one server on, or add your own.") } }
                                .onLongPressGesture { pendingRemoval = s }
                        }
                        Rectangle().fill(Palette.border).frame(height: 0.5).padding(.leading, 58)
                        let full = l.custom.count >= l.maxOwn
                        Button { adding = true } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 20) {
                                    Image(systemName: "plus").font(.system(size: 20, weight: .medium)).frame(width: 22, height: 22)
                                    Text(LocalizedStringKey(kind == .files ? "Add a file server" : "Add a STUN/TURN server")).font(roboto(16, .medium))
                                    Spacer()
                                }
                                .foregroundStyle(full ? Palette.textMuted.opacity(0.5) : Palette.accentBlue)
                                if full {
                                    Text(kind == .files ? "Limit reached: \(l.maxOwn) personal file servers. Remove one to add another."
                                                        : "Limit reached: \(l.maxOwn) personal call servers. Remove one to add another.")
                                        .font(roboto(15)).foregroundStyle(Palette.settingsSubText).padding(.leading, 42).padding(.top, 4)
                                }
                            }
                            .padding(.horizontal, 16).padding(.vertical, 15).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(full)
                        .accessibilityIdentifier("addOtherServer")
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(isPresented: $adding) { AddOtherServerView(kind: kind) }
        .onAppear { tick += 1 }
        .task(id: list.active) {
            while !Task.isCancelled {
                let targets = list.active
                var results: [String: Int?] = [:]
                let isCalls = kind == .calls
                await withTaskGroup(of: (String, Int?).self) { g in
                    for t in targets { g.addTask { (t, isCalls ? await stunPing(t) : await RelaySettings.ping(t)) } }
                    for await (t, v) in g { results[t] = v }
                }
                pings = results
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .overlay {
            if let s = pendingDefault {
                let wasOn = !list.disabled.contains(s)
                MaterialAlert(title: wasOn ? "Turn off this server?" : "Turn this server back on?",
                              confirm: wasOn ? "Turn off" : "Turn back on", confirmColor: wasOn ? Color(hex: 0xf85149) : Palette.accentBlue,
                              onDismiss: { pendingDefault = nil }, onConfirm: {
                                  pendingDefault = nil
                                  if list.setDefault(s, enabled: !wasOn) { tick += 1; Toast.shared.show(wasOn ? "Server turned off" : "Server turned back on") }
                                  else { Toast.shared.show("Keep at least one server on, or add your own.") }
                              }) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(label(s)).font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.7))
                        if wasOn { Text("You can turn it back on with a long press.").font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.7)) }
                    }
                }
            }
            if let r = pendingRemoval {
                MaterialAlert(title: "Remove this server?", confirm: "Remove", confirmColor: Color(hex: 0xf85149),
                              onDismiss: { pendingRemoval = nil }, onConfirm: {
                                  pendingRemoval = nil
                                  if list.remove(r.address) { tick += 1; Toast.shared.show("Server removed") }
                                  else { Toast.shared.show("Keep at least one server on, or add your own.") }
                              }) {
                    Text(r.name.isEmpty ? r.address : r.name).font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.7))
                }
            }
        }
    }

    private func row(title: String, middle: String? = nil, type: String?, on: Bool, ping: Int??) -> some View {
        ServerRow(title: title, middle: middle.map { m in type.map { "\($0) · \(m)" } ?? m } ?? type, on: on, ping: ping)
    }
}

// "Add a file server" (https address, name) or "Add a STUN/TURN server" (host:port, its type).
struct AddOtherServerView: View {
    let kind: OtherServersView.Kind
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var account: Account
    @State private var fileError: String?
    @State private var address = ""
    @State private var name = ""
    @State private var turn = true
    @State private var active = true
    @State private var username = ""
    @State private var password = ""
    @State private var testing = false
    @State private var tested: Bool?

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: kind == .files ? "Add a file server" : "Add a call server")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if kind == .files { addressField }
                    if kind == .files {
                        Text("Name (optional)").font(roboto(13, .semibold)).foregroundStyle(Palette.textMuted).padding(.leading, 12).padding(.bottom, 6).padding(.top, 16)
                        TextField("", text: $name, prompt: Text("My server").foregroundColor(Palette.textWhite.opacity(0.35)))
                            .font(roboto(16)).foregroundStyle(Palette.textWhite)
                            .padding(.horizontal, 16).frame(height: 56)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.border, lineWidth: 1))
                        // A small signed upload, then deleted (FileTransfer.test).
                        Button(action: testFiles) {
                            Text(LocalizedStringKey(testing ? "Testing…" : tested == true ? "✓ Server reachable" : tested == false ? "⚠ Test failed — try again" : "Test the server"))
                                .font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
                                .frame(maxWidth: .infinity).frame(height: 40)
                                .overlay(Capsule().stroke(Palette.border, lineWidth: 1))
                        }
                        .disabled(testing)
                        .padding(.top, 20)
                        .accessibilityIdentifier("testFileServer")
                        // The server may answer but refuse the upload: the exact reason.
                        if tested == false, let why = fileError {
                            Text(String(format: String(localized: "Reason: %@", bundle: AppLanguage.bundle), String(localized: String.LocalizationValue(why), bundle: AppLanguage.bundle)))
                                .font(roboto(13)).foregroundStyle(Color(hex: 0xd29922)).lineSpacing(3).padding(.top, 8)
                        }
                    } else {
                        callForm
                    }
                    HStack {
                        (kind == .files ? Text("Use for uploads") : Text("Use this server")).font(roboto(16)).foregroundStyle(Palette.textWhite)
                        Spacer()
                        CouraSwitch(isOn: $active)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Palette.infoCard))
                    .padding(.top, 20)
                    Button(action: add) {
                        Text("Add").font(roboto(14, .semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 40).background(Capsule().fill(Palette.appAccent))
                    }
                    .padding(.top, 24)
                }
                .padding(16)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    private var fileAddress: String {
        let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.hasSuffix("/upload") ? a : a + "/upload"
    }

    private func testFiles() {
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { Toast.shared.show("⚠ Address required"); return }
        guard let sk = account.privateKey() else { return }
        testing = true; tested = nil; fileError = nil
        let a = fileAddress
        Task {
            let why = await FileTransfer.test(a, accountSk: sk)
            testing = false; tested = why == nil; fileError = why
            if let why {
                Toast.shared.show(String(format: String(localized: "⚠ Server: %@", bundle: AppLanguage.bundle), String(localized: String.LocalizationValue(why), bundle: AppLanguage.bundle)))
            } else {
                Toast.shared.show("✓ Server reachable — upload accepted")
            }
        }
    }

    private func label(_ text: LocalizedStringKey) -> some View {
        Text(text).font(roboto(13, .bold)).foregroundStyle(Palette.textWhite.opacity(0.45)).padding(.top, 20).padding(.bottom, 8)
    }
    private func field(_ text: Binding<String>, secure: Bool = false, prompt: String = "") -> some View {
        Group {
            if secure { SecureField("", text: text) } else {
                TextField("", text: text, prompt: Text(prompt).foregroundColor(Palette.textWhite.opacity(0.35)))
            }
        }
        .font(roboto(16)).foregroundStyle(Palette.textWhite).textInputAutocapitalization(.never).autocorrectionDisabled()
        .padding(.horizontal, 16).frame(height: 56)
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.border, lineWidth: 1))
        .onChange(of: text.wrappedValue) { _, _ in tested = nil }
    }

    private var addressField: some View {
        VStack(alignment: .leading, spacing: 0) {
        (kind == .files ? Text("Address") : Text("ADDRESS (host:port)")).font(roboto(13, .semibold)).foregroundStyle(Palette.textMuted).padding(.leading, 12).padding(.bottom, 6)
        TextField("", text: $address, prompt: (kind == .files ? Text("https://my-server.example.com/upload") : Text("my-server.example.com:3478")).foregroundColor(Palette.textWhite.opacity(0.35)))
            .font(roboto(16)).foregroundStyle(Palette.textWhite).textInputAutocapitalization(.never).autocorrectionDisabled()
            .keyboardType(.URL).padding(.horizontal, 16).frame(height: 56)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.border, lineWidth: 1))
        }
    }

    @ViewBuilder private var callForm: some View {
        HStack(spacing: 0) {
            ForEach([("TURN", true), ("STUN", false)], id: \.0) { name, isTurn in
                Text(name).font(roboto(14, .semibold)).foregroundStyle(turn == isTurn ? .white : Palette.textWhite)
                    .frame(maxWidth: .infinity).frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: 10).fill(turn == isTurn ? Palette.appAccent : Color.clear))
                    .contentShape(Rectangle())
                    .onTapGesture { turn = isTurn; tested = nil }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg))
        .padding(.top, 16)
        Text(turn ? "Relays the call when a direct connection is impossible. Required to use only your own servers."
                  : "Only helps discover your public address. Not enough on many mobile networks.")
            .font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.55)).lineSpacing(3).padding(.top, 8)
        addressField.padding(.top, 20)
        if turn {
            label("USERNAME")
            field($username)
            label("PASSWORD")
            field($password, secure: true)
            Text("Kept only on this phone, in COURA's private storage.")
                .font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.55)).lineSpacing(3).padding(.top, 8)
        }
        Button {
            let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !a.isEmpty else { Toast.shared.show("⚠ Address required"); return }
            testing = true; tested = nil
            let type = turn ? "turn" : "stun", u = username, p = password
            Task {
                let ok = await IceTest.run(address: a, type: type, username: u, password: p)
                testing = false; tested = ok
                Toast.shared.show(ok ? "✓ Server reachable" : "⚠ Server unreachable")
            }
        } label: {
            Text(LocalizedStringKey(testing ? "Testing…" : tested == true ? "✓ Server reachable" : tested == false ? "⚠ Server unreachable — try again" : "Test the server"))
                .font(roboto(15, .medium)).foregroundStyle(Palette.textWhite)
                .frame(maxWidth: .infinity).frame(height: 44)
                .overlay(Capsule().stroke(Palette.border, lineWidth: 1))
        }
        .disabled(testing)
        .padding(.top, 20)
        .accessibilityIdentifier("testIceServer")
        if turn {
            Text("For TURN, the test checks the username and password too (not just whether the server answers).")
                .font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.55)).lineSpacing(3).padding(.top, 8)
        }
    }

    private func add() {
        let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { Toast.shared.show("⚠ Address required"); return }
        if kind == .files {
            guard a.lowercased().hasPrefix("https://"), URLComponents(string: a)?.host != nil else {
                Toast.shared.show("⚠ Invalid address — must use https:// and point to a public host"); return
            }
            ServerList.files.add(a.hasSuffix("/upload") ? a : a + "/upload", name: name.trimmingCharacters(in: .whitespaces), active: active)
        } else {
            // The type is kept as the name of a call server (shown "TURN · host:port").
            let u = username.trimmingCharacters(in: .whitespaces)
            ServerList.calls.add(a, name: turn ? "turn" : "stun", active: active,
                                 username: turn && !u.isEmpty ? u : nil, credential: turn && !password.isEmpty ? password : nil)
        }
        Toast.shared.show("✓ Server added")
        dismiss()
    }
}
