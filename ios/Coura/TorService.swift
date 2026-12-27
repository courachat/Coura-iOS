import SwiftUI
import Network
#if canImport(TorShim)
import TorShim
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

    enum Status: Equatable { case off, starting(Int), active, failed(String) }
    @Published private(set) var status: Status = .off
    nonisolated static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static var available: Bool {
        #if canImport(TorShim)
        return true
        #else
        return false
        #endif
    }

    private var started = false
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
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on { start() } else { status = .off; Net.reset() }
    }

    // Started once per process (tor cannot be restarted inside it); its progress read from its log.
    func start() {
        guard Self.enabled else { return }
        Net.reset()
        if case .active = status { return }
        #if canImport(TorShim)
        if !started {
            started = true
            try? FileManager.default.removeItem(at: logFile)
            let args = ["tor", "--ignore-missing-torrc", "--DataDirectory", dataDir.path, "--SocksPort", String(Self.socksPort),
                        "--ClientOnly", "1", "--AvoidDiskWrites", "1", "--ClientUseIPv6", "1", "--Log", "notice file " + logFile.path]
            // tor blocks the thread it runs on, for the life of the process.
            let thread = Thread {
                var argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
                let cfg = tor_main_configuration_new()
                _ = argv.withUnsafeMutableBufferPointer { tor_main_configuration_set_command_line(cfg, Int32(args.count), $0.baseAddress) }
                _ = tor_run_main(cfg)
            }
            thread.name = "tor"
            thread.stackSize = 8 << 20
            thread.start()
        }
        status = .starting(0)
        watcher?.cancel()
        watcher = Task { [weak self] in
            let deadline = Date().addingTimeInterval(180)
            while !Task.isCancelled, Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                let log = (try? String(contentsOf: self.logFile, encoding: .utf8)) ?? ""
                if let r = log.range(of: "Bootstrapped ", options: .backwards),
                   let pct = Int(log[r.upperBound...].prefix { $0.isNumber }) {
                    if pct >= 100 { self.status = .active; Net.reset(); return }
                    self.status = .starting(pct)
                }
            }
            self?.status = .failed(String(localized: "Connection timed out", bundle: AppLanguage.bundle))
        }
        #else
        status = .failed(String(localized: "Couldn't start the bridges", bundle: AppLanguage.bundle))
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
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            IconToggleRow(icon: "coura_tor", iconSize: 22, gap: 20, title: "Tor",
                          note: "Route all app traffic through the Tor network to hide your IP address and strengthen your anonymity. Applies to every account on this phone.",
                          isOn: Binding(get: { on }, set: { v in on = v; tor.setEnabled(v) }))
            if on {
                HStack(spacing: 8) {
                    if case .starting(let p) = tor.status {
                        ProgressView(value: Double(p), total: 100).tint(Palette.appAccent).frame(width: 80)
                    }
                    Text(tor.label).font(roboto(13)).foregroundStyle(Palette.textMuted)
                }
                .padding(.leading, 60).padding(.bottom, 10)
            }
        }
    }
}
