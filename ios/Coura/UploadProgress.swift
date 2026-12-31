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

// The circle on a file going out (Android UploadCircle): the upload's progress with ✕ to cancel it;
// once failed, the upload arrow sends it again from the start (file servers have no resume).
struct UploadCircle: View {
    let messageId: String
    let failed: Bool
    let size: CGFloat
    var iconSize: CGFloat? = nil
    let onRetry: () -> Void
    @ObservedObject private var progress = UploadProgress.shared
    @State private var spin = false

    var body: some View {
        let icon = iconSize ?? size * 0.56
        let p = progress.value[messageId] ?? 0
        ZStack {
            Circle().fill(Color.white.opacity(0.1))
            if !failed {
                // Turns while the file is prepared, then shows the upload alone from 0 to 100 %.
                if p > 0 {
                    Circle().trim(from: 0, to: p).stroke(Color.white, lineWidth: 2)
                        .rotationEffect(.degrees(-90)).padding(3)
                } else {
                    Circle().trim(from: 0, to: 0.28).stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(spin ? 360 : 0)).padding(3)
                        .onAppear { withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) { spin = true } }
                }
                Image(systemName: "xmark").font(.system(size: icon * 0.55, weight: .semibold)).foregroundStyle(.white)
            } else {
                VStack(spacing: icon * 0.08) {
                    Image(systemName: "arrow.up").font(.system(size: icon * 0.62, weight: .semibold))
                    Rectangle().frame(width: icon * 0.62, height: max(2, icon * 0.09))
                }
                .foregroundStyle(Color.white.opacity(0.85))
            }
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .onTapGesture { if failed { onRetry() } else { progress.cancel(messageId) } }
        .accessibilityLabel(Text(failed ? "Retry upload" : "Cancel upload"))
    }
}

// What a document or audio file going out says in place of its size (Android UploadingBubble).
struct UploadStatusText: View {
    let messageId: String
    let failed: Bool
    let size: Int64
    let fg: Color
    @ObservedObject private var progress = UploadProgress.shared
    var body: some View {
        let p = progress.value[messageId] ?? 0
        Text(failed ? String(localized: "Upload failed", bundle: AppLanguage.bundle)
             : p > 0 ? String(format: String(localized: "Uploading… %lld%%", bundle: AppLanguage.bundle), Int(p * 100))
             : String(format: String(localized: "Uploading… %@", bundle: AppLanguage.bundle), formatSize(size)))
            .font(roboto(11)).foregroundStyle(failed ? Color(hex: 0xff8a80) : fg.opacity(0.6)).lineLimit(1)
    }
}

// A video going out: "42%" (or its size, or "Failed") at the bottom left, the time at the bottom
// right, straight on the veil (Android UploadingVideoBubble).
struct UploadVideoLabels: View {
    let messageId: String
    let failed: Bool
    let size: Int64
    let time: String
    @ObservedObject private var progress = UploadProgress.shared
    var body: some View {
        let p = progress.value[messageId] ?? 0
        HStack(alignment: .bottom) {
            Text(failed ? String(localized: "ctx.upload.failedShort", bundle: AppLanguage.bundle) : p > 0 ? "\(Int(p * 100))%" : formatSize(size))
                .font(roboto(12, .semibold))
            Spacer(minLength: 8)
            Text(time).font(roboto(11))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }
}
