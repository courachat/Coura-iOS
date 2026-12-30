import SwiftUI
import Network
#if canImport(TorShim)
import TorShim
#endif
#if canImport(IPtProxy)
import IPtProxy
#endif

// Tor (Android TorManager), for every account on this phone: tor runs inside the app and all of
// COURA's traffic (relays, files, previews) goes through its SOCKS port. Fail-closed, as on
// Android: while Tor is chosen but not connected, nothing goes out at all. Calls stay off under
// Tor (they would reveal the IP address). The tor library comes from Tor.framework (iCepa).
@MainActor
final class TorService: ObservableObject {
    static let shared = TorService()
    static let enabledKey = "coura.tor.enabled"
    static let socksPort = 39050
    // Direct first; after a direct start that timed out, the next start goes through the bridges
    // (Android PREF_USE_BRIDGES).
    static let bridgesKey = "coura.tor.bridgesFirst"
    // Built-in obfs4 bridges, copied verbatim from the Android app (itself from the Tor Browser
    // list, tor-browser-build pt_config.json). Never edit them by hand.
    static let bridges = [
        "obfs4 37.218.245.14:38224 D9A82D2F9C2F65A18407B1D2B764F130847F8B5D cert=bjRaMrr1BRiAW8IE9U5z27fQaYgOhX1UCmOpg2pFpoMvo6ZgQMzLsaTzzQNTlm7hNcb+Sg iat-mode=0",
        "obfs4 209.148.46.65:443 74FAD13168806246602538555B5521A0383A1875 cert=ssH+9rP8dG2NLDN2XuFw63hIO/9MNNinLmxQDpVa+7kTOa9/m+tGWT1SmSYpQ9uTBGa6Hw iat-mode=0",
        "obfs4 146.57.248.225:22 10A6CD36A537FCE513A322361547444B393989F0 cert=K1gDtDAIcUfeLqbstggjIw2rtgIKqdIhUlHp82XRqNSq/mtAjp1BIC9vHKJ2FAEpGssTPw iat-mode=0",
        "obfs4 45.145.95.6:27015 C5B7CD6946FF10C5B3E89691A7D3F2C122D2117C cert=TD7PbUO0/0k6xYHMPW3vJxICfkMZNdkRrb63Zhl5j9dW3iRGiCx0A7mPhe5T2EDzQ35+Zw iat-mode=0",
        "obfs4 51.222.13.177:80 5EDAC3B810E12B01F6FD8050D2FD3E277B289A08 cert=2uplIpLQ0q9+0qMFrK5pkaYRDOe460LL9WHBvatgkuRr/SL31wBOEupaMMJ6koRE6Ld0ew iat-mode=0",
        "obfs4 212.83.43.95:443 BFE712113A72899AD685764B211FACD30FF52C31 cert=ayq0XzCwhpdysn5o0EyDUbmSOx3X/oTEbzDMvczHOdBJKlvIdHHLJGkZARtT4dcBFArPPg iat-mode=1",
        "obfs4 212.83.43.74:443 39562501228A4D5E27FCA4C0C81A01EE23AE3EE4 cert=PBwr+S8JTVZo6MPdHnkTwXJPILWADLqfMGoVvhZClMq/Urndyd42BwX9YFJHZnBB3H0XCw iat-mode=1",
    ]
    #if canImport(IPtProxy)
    private var ptController: IPtProxyController?
    #endif
    private var usingBridges = false

    enum Status: Equatable { case off, starting(Int), active, failed(String) }
    @Published private(set) var status: Status = .off
    // Tor's current bootstrap step (its control-protocol tag, e.g. "requesting_descriptors").
    @Published private(set) var step = ""

    // The step in words (Android TorManager.bootstrapMessage): chosen by step, never by percentage.
    var stepText: String {
        let key: String.LocalizationValue
        if step.isEmpty { key = "Initializing…" }
        else if step == "starting" { key = "Starting Tor…" }
        else if step == "done" { key = "Connected" }
        else if step.hasPrefix("requesting_") || step.hasPrefix("loading_") || step == "enough_dirinfo" { key = "Downloading the network directory…" }
        else if step.hasPrefix("ap_") || step == "circuit_create" { key = "Preparing a secure route…" }
        else { key = "Connecting to the Tor network…" }
        return String(localized: key, bundle: AppLanguage.bundle)
    }
    nonisolated static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static var available: Bool {
        #if canImport(TorShim)
        return true
        #else
        return false
        #endif
    }

    private var started = false
    // tor_run_main returned: tor stopped on its own (Android tor_stopped_early).
    nonisolated(unsafe) private static var exited = false
    private var watcher: Task<Void, Never>?

    private var dataDir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("tor")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private var logFile: URL { dataDir.appendingPathComponent("notice.log") }

    func setEnabled(_ on: Bool) {
        // Without the tor library in this build, Tor cannot be turned on (no fake protection).
        if on && !Self.available { UserDefaults.standard.set(false, forKey: Self.enabledKey); status = .failed(String(localized: "Couldn't start the bridges", bundle: AppLanguage.bundle)); return }
        // Offline, Tor could only fail after its timeout, and tor cannot start a second time in this
        // process: say why instead of trying (Android NetworkServersScreen).
        if on && !NetworkStatus.shared.online {
            UserDefaults.standard.set(false, forKey: Self.enabledKey)
            Toast.shared.show(String(format: String(localized: "⚠ Tor unavailable — %@", bundle: AppLanguage.bundle), String(localized: "no internet connection", bundle: AppLanguage.bundle)))
            return
        }
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on { start() } else { status = .off; Net.reset() }
    }

    // Started once per process (tor cannot be restarted inside it); its progress read from its log.
    // atLaunch: Tor was left on, it starts again with the app (Android tor_restarting toast).
    func start(atLaunch: Bool = false) {
        guard Self.enabled else { return }
        if atLaunch && !started { Toast.shared.show(String(localized: "🧅 Restarting Tor…", bundle: AppLanguage.bundle)) }
        Net.reset()
        if case .active = status { return }
        #if canImport(TorShim)
        if !started {
            started = true
            try? FileManager.default.removeItem(at: logFile)
            var args = ["tor", "--ignore-missing-torrc", "--DataDirectory", dataDir.path, "--SocksPort", String(Self.socksPort),
                        "--ClientOnly", "1", "--AvoidDiskWrites", "1", "--ClientUseIPv6", "1", "--Log", "notice file " + logFile.path]
            usingBridges = UserDefaults.standard.bool(forKey: Self.bridgesKey)
            if usingBridges {
                guard let addr = startObfs4() else {
                    status = .failed(String(localized: "Couldn't start the bridges", bundle: AppLanguage.bundle)); return
                }
                args += ["--UseBridges", "1", "--ClientTransportPlugin", "obfs4 socks5 " + addr]
                for b in Self.bridges { args += ["--Bridge", b] }
            }
            // tor blocks the thread it runs on, for the life of the process.
            let thread = Thread {
                var argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
                let cfg = tor_main_configuration_new()
                _ = argv.withUnsafeMutableBufferPointer { tor_main_configuration_set_command_line(cfg, Int32(args.count), $0.baseAddress) }
                _ = tor_run_main(cfg)
                TorService.exited = true
            }
            thread.name = "tor"
            thread.stackSize = 8 << 20
            thread.start()
            clog("TOR", "starting (bridges=" + String(usingBridges) + ")")
        }
        status = .starting(0)
        step = ""
        watcher?.cancel()
        watcher = Task { [weak self] in
            let deadline = Date().addingTimeInterval(180)
            while !Task.isCancelled, Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if Self.exited {
                    clog("TOR", "tor stopped before connecting")
                    self.status = .failed(String(localized: "Tor stopped before connecting", bundle: AppLanguage.bundle)); return
                }
                let log = (try? String(contentsOf: self.logFile, encoding: .utf8)) ?? ""
                if let r = log.range(of: "Bootstrapped ", options: .backwards),
                   let pct = Int(log[r.upperBound...].prefix { $0.isNumber }) {
                    // "Bootstrapped 45% (requesting_descriptors): …": the tag between brackets.
                    let rest = log[r.upperBound...]
                    if let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") {
                        self.step = String(rest[rest.index(after: open)..<close])
                    }
                    if pct >= 100 { self.status = .active; Net.reset(); clog("TOR", "connected (bridges=" + String(self.usingBridges) + ")"); return }
                    self.status = .starting(pct)
                }
            }
            guard let self else { return }
            // Fail closed: Tor stays the chosen mode and nothing goes out in clear; one toast says
            // why and what to do (Android tor_failed_closed).
            if !Task.isCancelled { Toast.shared.show(String(localized: "🧅 Tor can't connect — turn Tor off to connect without it", bundle: AppLanguage.bundle)) }
            // Lost the connection while starting: says so, and draws no conclusion about the
            // network blocking Tor (the bridges choice stays as it was).
            if !NetworkStatus.shared.online {
                clog("TOR", "start failed offline")
                self.status = .failed(String(localized: "no internet connection", bundle: AppLanguage.bundle)); return
            }
            // Only a start that ran out of time says the network may block Tor: the next start
            // tries the bridges (or direct again if the bridges failed too). tor cannot restart
            // inside this process, hence "restart the app".
            if !self.usingBridges {
                UserDefaults.standard.set(true, forKey: Self.bridgesKey)
                clog("TOR", "direct start timed out, bridges next start")
                self.status = .failed(String(localized: "Direct connection blocked — restart the app to go through bridges", bundle: AppLanguage.bundle))
            } else {
                UserDefaults.standard.set(false, forKey: Self.bridgesKey)
                self.status = .failed(String(localized: "Connection timed out", bundle: AppLanguage.bundle))
            }
        }
        #else
        status = .failed(String(localized: "Couldn't start the bridges", bundle: AppLanguage.bundle))
        #endif
    }

    // The obfs4 transport (IPtProxy); its local address for tor's ClientTransportPlugin.
    private func startObfs4() -> String? {
        #if canImport(IPtProxy)
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("pt_state")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if ptController == nil {
            ptController = IPtProxyController(dir.path, enableLogging: false, unsafeLogging: false, logLevel: "INFO", transportEvents: nil)
        }
        guard let c = ptController, (try? c.start(IPtProxyObfs4, proxy: "")) != nil else { return nil }
        let addr = c.localAddress(IPtProxyObfs4)
        return addr.isEmpty ? nil : addr
        #else
        return nil
        #endif
    }

    var label: String {
        switch status {
        case .off: return String(localized: "⚡ Direct connection", bundle: AppLanguage.bundle)
        case .starting: return String(localized: "🧅 Starting Tor…", bundle: AppLanguage.bundle)
        case .active: return String(localized: "🧅 Tor active — IP hidden", bundle: AppLanguage.bundle)
        case .failed(let why): return String(format: String(localized: "⚠ Tor unavailable — %@", bundle: AppLanguage.bundle), why)
        }
    }
}

// Every connection of the app goes through here: through Tor's SOCKS port when Tor is on, refused
// while it is not connected yet (fail-closed), and nowhere in COURA airplane mode.
enum Net {
    nonisolated(unsafe) private static var cached: URLSession?
    nonisolated(unsafe) private static var torActive = false

    static func reset() {
        cached = nil
        Task { @MainActor in torActive = TorService.shared.status == .active }
    }

    // Nothing may go out: airplane mode, or Tor chosen but not connected.
    static var blocked: Bool { AppSettings.airplaneOn || (TorService.enabled && !torActive) }

    static var session: URLSession {
        if let cached { return cached }
        let conf = URLSessionConfiguration.default
        // Each relay query is its own WebSocket: with iOS's default of a few connections per host,
        // the catch-up right after opening the app queued a lookup's sockets past their timeout
        // ("ID not found" for an ID that exists).
        conf.httpMaximumConnectionsPerHost = 32
        if TorService.enabled {
            if #available(iOS 17.0, *) {
                conf.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: UInt16(TorService.socksPort))))]
            }
            conf.urlCache = nil
            conf.httpCookieStorage = nil
        }
        let s = URLSession(configuration: conf)
        cached = s
        return s
    }
}

// Network and servers → Tor: the switch and its live status.
struct TorRow: View {
    @ObservedObject var tor = TorService.shared
    @AppStorage(TorService.enabledKey) private var on = false
    // Turned on here: "Connecting through Tor" over the screen until it connects or fails (Android TorProgressModal).
    @State private var connecting = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            IconToggleRow(icon: "coura_tor", iconSize: 22, gap: 20, title: "Tor",
                          note: "Route all app traffic through the Tor network to hide your IP address and strengthen your anonymity. Applies to every account on this phone.",
                          isOn: Binding(get: { on }, set: { v in on = v; tor.setEnabled(v); connecting = v && tor.status != .active }))
                .accessibilityIdentifier("torRow")
            if on {
                // Android's "Status" row under the switch: its value on the right (connected, failed in
                // red, starting with its progress). No latency probe here: it would not go through Tor.
                HStack(spacing: 8) {
                    Text("Status").font(roboto(17)).foregroundStyle(Palette.textWhite)
                    Spacer()
                    if case .starting(let p) = tor.status {
                        ProgressView(value: Double(p), total: 100).tint(Palette.appAccent).frame(width: 60)
                    }
                    if case .failed = tor.status {
                        Text("Connection failed").font(roboto(14, .semibold)).foregroundStyle(Palette.danger)
                            .accessibilityIdentifier("torStatus")
                    } else {
                        Text(tor.label).font(roboto(14, .semibold)).foregroundStyle(Palette.textMuted).lineLimit(1).minimumScaleFactor(0.7)
                            .accessibilityIdentifier("torStatus")
                    }
                }
                .padding(.leading, 58).padding(.trailing, 16).padding(.vertical, 13)
            }
        }
        .onChange(of: tor.status) { _, s in
            // Just turned on here and failed: the reason in a toast (Android tor_unavailable).
            if case .failed(let why) = s, connecting { Toast.shared.show(String(format: String(localized: "⚠ Tor unavailable — %@", bundle: AppLanguage.bundle), why)) }
            if case .starting = s {} else { connecting = false }
        }
        .fullScreenCover(isPresented: $connecting) {
            TorProgressModal(percent: { if case .starting(let p) = tor.status { return p }; return 0 }(), message: tor.stepText)
                .presentationBackground(.clear)
        }
    }
}

// "Connecting through Tor": the onion, the step in words and a bar.
private struct TorProgressModal: View {
    let percent: Int
    let message: String
    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            VStack(spacing: 0) {
                Image("coura_tor").renderingMode(.template).resizable().frame(width: 32, height: 32).foregroundStyle(Palette.textWhite)
                Text("Connecting through Tor").font(roboto(15, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 12)
                Text(message).font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(.top, 6)
                    .accessibilityIdentifier("torStatus")
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg2)
                        RoundedRectangle(cornerRadius: 8).fill(Palette.accentBlue).frame(width: g.size.width * CGFloat(min(max(percent, 0), 100)) / 100)
                    }
                }
                .frame(height: 6).padding(.top, 16)
                Text("\(percent)%").font(roboto(12)).foregroundStyle(Palette.textMuted).padding(.top, 8)
            }
            .padding(28).frame(width: 280)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.bgDark2))
        }
    }
}
