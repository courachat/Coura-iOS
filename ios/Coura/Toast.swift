import SwiftUI

// COURA's toast, as Android's CouraToastHost: a dark, nearly opaque pill near the bottom, shown five
// seconds over any screen, fading in and out.
@MainActor
final class Toast: ObservableObject {
    static let shared = Toast()
    @Published private(set) var message: String?
    private var request = 0

    func show(_ text: String) {
        request += 1
        let id = request
        withAnimation(.easeInOut(duration: 0.3)) { message = text }
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if id == request { withAnimation(.easeInOut(duration: 0.3)) { message = nil } }
        }
    }
}

struct ToastHost: View {
    @ObservedObject var toast = Toast.shared
    var body: some View {
        VStack {
            Spacer()
            if let message = toast.message {
                Text(LocalizedStringKey(message))
                    .font(roboto(13, .medium)).foregroundStyle(.white).multilineTextAlignment(.center)
                    .padding(.horizontal, 18).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Color(hex: 0x0E1A2B, alpha: 0.88)))
                    .padding(.bottom, 100)
                    .transition(.opacity)
                    .accessibilityIdentifier("toast")
            }
        }
        .allowsHitTesting(false)
    }
}
