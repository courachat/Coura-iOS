import SwiftUI
import Network

// Whether the phone has a network (Android NetworkStatus): on a move from offline to online, a toast
// once and every pending send retried at once rather than at the next pass.
@MainActor
final class NetworkStatus: ObservableObject {
    static let shared = NetworkStatus()
    static let restored = Notification.Name("coura.connectionRestored")
    @Published private(set) var online = true
    // On mobile data or a personal hotspot (Android onMeteredNetwork): "Wi-Fi only" downloads wait.
    @Published private(set) var expensive = false
    private var seen = false
    private let monitor = NWPathMonitor()
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { path in
            let now = path.status == .satisfied
            let costly = path.isExpensive || path.isConstrained
            Task { @MainActor in
                let was = NetworkStatus.shared.expensive
                NetworkStatus.shared.expensive = costly
                let first = !NetworkStatus.shared.seen, wasOnline = NetworkStatus.shared.online
                NetworkStatus.shared.seen = true
                NetworkStatus.shared.update(now)
                // On Wi-Fi again (or back online on it), or already on it at launch: the files left waiting come (Android
                // WaitingDownloads.catchUp).
                if now && !costly && (was || first || !wasOnline) { MediaDownloads.catchUp() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "coura.network"))
    }

    private func update(_ now: Bool) {
        let was = online
        online = now
        guard !was && now else { return }
        clog("NET", "connection restored")
        Toast.shared.show(String(localized: "✓ Connection restored", bundle: AppLanguage.bundle))
        NotificationCenter.default.post(name: Self.restored, object: nil)
    }
}
