import SwiftUI
import AVFoundation

// A picked file waiting above the writing field (Android attachedUris): sent with the next tap on
// send, the typed text as its caption.
struct PendingFile: Identifiable {
    let id = UUID()
    let data: Data
    let name: String
    let mime: String
    // Picked in Files: sent as it is (no resizing).
    var original = false
    var isMedia: Bool { mime.hasPrefix("image/") || mime.hasPrefix("video/") || mime.hasPrefix("audio/") }
    var isPhotoOrVideo: Bool { mime.hasPrefix("image/") || mime.hasPrefix("video/") }
}

// The bar of picked files (Android's attachment preview): small pictures that scroll, each with a
// red ✕ to take it out; the view-once switch fixed on the right while a photo, a video or an audio
// file is there (never in key mode).
struct AttachmentTray: View {
    @Binding var files: [PendingFile]
    var viewOnce: Binding<Bool>? = nil
    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(files) { f in
                        PendingThumb(file: f)
                            .frame(width: 56, height: 56)
                            .overlay(alignment: .topTrailing) {
                                Text("✕").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                    .frame(width: 18, height: 18).background(Circle().fill(Color(hex: 0xff5555)))
                                    .contentShape(Circle())
                                    .onTapGesture { files.removeAll { $0.id == f.id } }
                                    .accessibilityIdentifier("pendingRemove")
                            }
                    }
                }
            }
            if let viewOnce, files.contains(where: { $0.isMedia }) {
                ViewOnceToggleBadge(isOn: viewOnce.wrappedValue) { viewOnce.wrappedValue.toggle() }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Palette.bgDark2)
        .accessibilityIdentifier("attachmentTray")
    }

    // Photos and videos picked together go as one album; the rest one by one (Android sendMsg).
    static func dispatch(_ files: [PendingFile], send: (PendingFile, (String, Int, Int)?) -> Void) {
        let media = files.filter(\.isPhotoOrVideo)
        let gid = media.count > 1 ? UUID().uuidString.lowercased() : nil
        for (i, f) in media.enumerated() { send(f, gid.map { ($0, i, media.count) }) }
        for f in files where !f.isPhotoOrVideo { send(f, nil) }
    }
}

// A picked file's small picture: the photo, a video's first image, else its type's icon.
private struct PendingThumb: View {
    let file: PendingFile
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg2)
            if let image {
                Image(uiImage: image).resizable().scaledToFill().frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: file.mime.hasPrefix("audio/") ? "music.note" : file.mime.hasPrefix("video/") ? "video" : "doc")
                    .font(.system(size: 20)).foregroundStyle(Palette.textMuted)
            }
            if file.mime.hasPrefix("video/") {
                Image(systemName: "play.fill").font(.system(size: 12)).foregroundStyle(.white)
                    .frame(width: 22, height: 22).background(Circle().fill(Color.black.opacity(0.4)))
            }
        }
        .task(id: file.id) {
            let data = file.data, mime = file.mime
            image = await Task.detached { () -> UIImage? in
                if mime.hasPrefix("image/") { return UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 160, height: 160)) }
                guard mime.hasPrefix("video/") else { return nil }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-" + UUID().uuidString + ".mp4")
                guard (try? data.write(to: url)) != nil else { return nil }
                defer { try? FileManager.default.removeItem(at: url) }
                let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 160, height: 160)
                return (try? gen.copyCGImage(at: .zero, actualTime: nil)).map { UIImage(cgImage: $0) }
            }.value
        }
    }
}
