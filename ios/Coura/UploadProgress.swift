import SwiftUI

// How far each file upload is (Android uploadStates): shown under the file while it goes out.
@MainActor
final class UploadProgress: ObservableObject {
    static let shared = UploadProgress()
    @Published private(set) var value: [String: Double] = [:]
    func set(_ id: String, _ p: Double) { value[id] = min(max(p, 0), 1) }
    func done(_ id: String) { value[id] = nil; tasks[id] = nil }

    // Cancelling (Android's ✕ on a file going out): the running request stops, no other server is
    // tried, and the message shows "Retry upload".
    private var tasks: [String: URLSessionTask] = [:]
    private(set) var cancelled: Set<String> = []
    func attach(_ id: String, _ task: URLSessionTask) { tasks[id] = task; cancelled.remove(id) }
    func cancel(_ id: String) { cancelled.insert(id); tasks[id]?.cancel(); tasks[id] = nil; value[id] = nil }

    final class Delegate: NSObject, URLSessionTaskDelegate {
        let id: String
        init(id: String) { self.id = id }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let id = self.id
            Task { @MainActor in UploadProgress.shared.attach(id, task) }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                        totalBytesExpectedToSend: Int64) {
            let p = Double(totalBytesSent) / Double(max(totalBytesExpectedToSend, 1))
            let id = self.id
            Task { @MainActor in UploadProgress.shared.set(id, p) }
        }
    }
}

// Under my file while it goes out: "Uploading… 42 %"; failed: "Retry upload" (the bubble's tap).
struct UploadStateLine: View {
    let messageId: String
    let failed: Bool
    let sent: Bool
    @ObservedObject private var progress = UploadProgress.shared
    var body: some View {
        let ink: Color = sent ? .white.opacity(0.8) : Palette.textMuted
        HStack(spacing: 6) {
            if failed {
                Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .semibold))
                Text("Retry upload").font(roboto(12, .medium))
            } else if let p = progress.value[messageId] {
                ProgressView(value: p).tint(.white).frame(width: 60)
                Text(String(format: String(localized: "Uploading… %lld%%", bundle: AppLanguage.bundle), Int(p * 100))).font(roboto(12))
                Button { progress.cancel(messageId) } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Cancel upload"))
            }
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 10).padding(.bottom, 4)
    }
}
