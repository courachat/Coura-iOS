import SwiftUI
import Network

// Whether the phone has a network (Android NetworkStatus): on a move from offline to online, a toast
// once and every pending send retried at once rather than at the next pass.
@MainActor
final class NetworkStatus: ObservableObject {
    static let shared = NetworkStatus()
    static let restored = Notification.Name("coura.connectionRestored")
    @Published private(set) var online = true
    private let monitor = NWPathMonitor()
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { path in
            let now = path.status == .satisfied
            Task { @MainActor in NetworkStatus.shared.update(now) }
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
