import SwiftUI
import UIKit

// Android's FLAG_SECURE on every screen: no screenshot or recording shows COURA, and the app switcher
// shows a cover instead of the chats. Three parts on iOS:
// - the window drawn inside a secure text field's layer, which iOS leaves out of screenshots,
//   recordings and mirroring (content shows black there);
// - a cover while the screen is recorded or mirrored (UIScreen.isCaptured);
// - a cover while COURA is not in front (the app switcher's snapshot).
// Off in the UI tests (Android: off in the emulator test build), except the test that checks it.
enum ScreenGuard {
    static var enabled: Bool {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-uitestScreenGuard") { return true }
        return !args.contains(where: { $0.hasPrefix("-uitest") })
    }
}

// Placed once in the root: secures the window it ends up in.
struct SecureWindowAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> AnchorView { AnchorView() }
    func updateUIView(_ uiView: AnchorView, context: Context) {}

    final class AnchorView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard ScreenGuard.enabled, let window, !SecureWindowAnchor.secured.contains(ObjectIdentifier(window)) else { return }
            SecureWindowAnchor.secured.insert(ObjectIdentifier(window))
            DispatchQueue.main.async { window.drawSecurely() }
        }
    }
    @MainActor static var secured = Set<ObjectIdentifier>()
}

extension UIWindow {
    // The window's layer moved into a secure text field's own layer: iOS keeps secure content out of
    // every capture. Views, touches and accessibility stay as they are.
    @MainActor func drawSecurely() {
        let field = UITextField()
        field.isSecureTextEntry = true
        field.isUserInteractionEnabled = false
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        field.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
        field.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        layer.superlayer?.addSublayer(field.layer)
        guard let secure = field.layer.sublayers?.last else { return }
        secure.addSublayer(layer)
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
