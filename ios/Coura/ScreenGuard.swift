import SwiftUI
import UIKit

// Android's FLAG_SECURE, as far as iOS allows without breaking the app: COURA is covered while the
// screen is recorded or mirrored (UIScreen.isCaptured) and in the app switcher's snapshot. iOS gives
// apps no way to block a screenshot itself (drawing the window in a secure layer hid it, but
// touches no longer reached the app). Off in the UI tests (Android: off in the emulator test build).
enum ScreenGuard {
    static var enabled: Bool {
        let args = ProcessInfo.processInfo.arguments
        return !args.contains(where: { $0.hasPrefix("-uitest") })
    }
}

// The covers: recording or mirroring, and the app switcher.
struct ScreenCovers: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @State private var captured = UIScreen.main.isCaptured
    func body(content: Content) -> some View {
        content
            .overlay {
                if ScreenGuard.enabled && (captured || phase != .active) {
                    // Plain: nothing of COURA, nor of a disguise, shows in the app switcher.
                    Palette.bgDark.ignoresSafeArea()
                    .accessibilityHidden(true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
                captured = UIScreen.main.isCaptured
            }
    }
}
