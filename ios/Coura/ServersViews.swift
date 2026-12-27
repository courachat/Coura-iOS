import SwiftUI
import Network

// Which relays COURA uses, as Android's NostrRelayManager: the built-in ones (each can be turned
// off with a long press), the user's own (up to 4), and whether the built-in ones are used at all.
// Never left with no relay.
enum RelaySettings {
    struct Custom: Codable, Equatable { var address: String; var name: String; var active: Bool }
    private static let useKey = "coura.relays.useDefaults", disabledKey = "coura.relays.disabled", customKey = "coura.relays.custom"
    static let maxOwn = 4
    static var allKeys: [String] { [useKey, disabledKey, customKey] }

    static var useDefaults: Bool { UserDefaults.standard.object(forKey: useKey) as? Bool ?? true }
    static var disabled: Set<String> { Set(UserDefaults.standard.stringArray(forKey: disabledKey) ?? []) }
    static var custom: [Custom] {
        guard let d = UserDefaults.standard.data(forKey: customKey) else { return [] }
        return (try? JSONDecoder().decode([Custom].self, from: d)) ?? []
    }
    static var enabledDefaults: [String] { RelayPool.defaultRelays.filter { !disabled.contains($0) } }

    // What every connection uses.
    static var active: [String] {
        let list = (useDefaults ? enabledDefaults : []) + custom.filter(\.active).map(\.address)
        return list.isEmpty ? RelayPool.defaultRelays : Array(NSOrderedSet(array: list)) as! [String]
    }

    private static func saveCustom(_ list: [Custom]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: customKey)
    }

    // false when refused (it would leave no relay at all).
    static func setUseDefaults(_ on: Bool) -> Bool {
        if !on && !custom.contains(where: \.active) { return false }
        UserDefaults.standard.set(on, forKey: useKey)
        return true
    }
    static func setDefault(_ url: String, enabled: Bool) -> Bool {
        if !enabled && !enabledDefaults.contains(where: { $0 != url }) && !custom.contains(where: \.active) { return false }
        var d = disabled
        if enabled { d.remove(url) } else { d.insert(url) }
        UserDefaults.standard.set(Array(d), forKey: disabledKey)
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
        guard !AppSettings.airplaneOn, let comps = URLComponents(string: url), let host = comps.host else { return nil }
        let port = NWEndpoint.Port(integerLiteral: NWEndpoint.Port.IntegerLiteralType(comps.port ?? 443))
        let start = Date()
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
        guard isValid(url), !AppSettings.airplaneOn, let u = URL(string: url) else { return false }
        let task = URLSession.shared.webSocketTask(with: u)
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
                        Text(adding ? "Adding…" : "Add").font(roboto(14, .semibold)).foregroundStyle(.white)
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
