import SwiftUI
import AVFoundation
import CryptoKit
import PhotosUI

// A poll's photo or video (Android PollMedia): one for the question, one per answer at most. Encrypted
// and uploaded like any file (random key); the key travels inside the poll, itself encrypted in its
// conversation. A video also has a small picture of its first frame under the same key, shown on the
// card; the video itself is fetched on tap. Wire: {"u","k"} and, for a video, "v": true and "tu";
// "w"/"h" when known. The question's is "m", the answers' "om" (null where an answer has none).
struct PollMediaRef: Equatable {
    var url: String
    var key: String
    var video: Bool
    var thumbUrl = ""
    var w = 0
    var h = 0
    // What the card shows: the picture itself, or a video's first frame.
    var shownUrl: String { video ? thumbUrl : url }

    // A received one, checked: https links, a key of the right shape.
    static func parse(_ any: Any?) -> PollMediaRef? {
        guard let o = any as? [String: Any], let u = o["u"] as? String, u.hasPrefix("https://"), u.count < 500,
              let k = o["k"] as? String, (20...100).contains(k.count) else { return nil }
        let video = o["v"] as? Bool == true
        var tu = ""
        if video {
            guard let t = o["tu"] as? String, t.hasPrefix("https://"), t.count < 500 else { return nil }
            tu = t
        }
        let clamp = { (v: Any?) in min(max((v as? NSNumber)?.intValue ?? 0, 0), 20000) }
        return PollMediaRef(url: u, key: k, video: video, thumbUrl: tu, w: clamp(o["w"]), h: clamp(o["h"]))
    }

    var dict: [String: Any] {
        var o: [String: Any] = ["u": url, "k": key]
        if video { o["v"] = true; o["tu"] = thumbUrl }
        if w > 0 && h > 0 { o["w"] = w; o["h"] = h }
        return o
    }
}

extension PollSpec {
    var media: PollMediaRef? { PollMediaRef.parse(extra["m"]) }
    func optionMedia(_ i: Int) -> PollMediaRef? {
        guard let om = extra["om"] as? [Any], i < om.count else { return nil }
        return PollMediaRef.parse(om[i])
    }
}

// A photo or video picked on this phone for a poll, or one it already had (an edit).
enum PollPick: Equatable {
    case local(Data, video: Bool)
    case remote(PollMediaRef)
    var isVideo: Bool { switch self { case .local(_, let v): return v; case .remote(let r): return r.video } }
}

// The decrypted files behind a poll's links, kept per account (encrypted on disk like any media).
@MainActor
final class PollMediaStore: ObservableObject {
    static let shared = PollMediaStore()
    @Published private(set) var tick = 0
    private var running = Set<String>()

    private static func name(_ url: String) -> String {
        "poll-" + SHA256.hash(data: Data(url.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
    }
    private static func localName(_ url: String, video: Bool) -> String { name(url) + (video ? ".mp4" : ".jpg") }

    // The readable file, when it is here.
    func local(_ url: String, video: Bool = false) -> URL? {
        let n = Self.localName(url, video: video)
        guard FileManager.default.fileExists(atPath: FileTransfer.storedURL(n).path) else { return nil }
        return FileTransfer.url(n)
    }

    // Fetched once; with nothing tapped only from a known server (Android isAutoDownloadHost).
    func fetch(_ url: String, key: String, video: Bool = false) {
        let n = Self.localName(url, video: video)
        guard local(url, video: video) == nil, !running.contains(n), FileTransfer.isAutoDownloadHost(url),
              let k = Data(base64Encoded: key) else { return }
        running.insert(n)
        Task {
            defer { running.remove(n) }
            guard let body = await FileTransfer.download(url), let plain = try? FileTransfer.open(body, key: k),
                  FileTransfer.store(plain, id: Self.name(url), ext: video ? "mp4" : "jpg") != nil else { return }
            tick += 1
        }
    }

    // Kept here at once: the sender never downloads its own poll back.
    private func keep(_ data: Data, url: String, video: Bool) {
        _ = FileTransfer.store(data, id: Self.name(url), ext: video ? "mp4" : "jpg")
    }

    // Uploads a picked photo or video. nil when it could not be sent.
    func upload(_ pick: PollPick, accountSk: Data) async -> PollMediaRef? {
        switch pick {
        case .remote(let r): return r
        case .local(let data, let video):
            if video {
                // Without its metadata (place, phone), as any video sent.
                let clean = await FileSender.stripVideo(data) ?? data
                guard let frame = await Self.firstFrame(clean), let frameJpeg = Self.scaled(frame, 640).jpegData(compressionQuality: 0.8),
                      let sealed = try? FileTransfer.seal(clean),
                      let url = await FileTransfer.upload(sealed.body, accountSk: accountSk),
                      let frameBody = try? FileTransfer.seal(frameJpeg, key: sealed.key),
                      let thumbUrl = await FileTransfer.upload(frameBody, accountSk: accountSk) else { return nil }
                keep(clean, url: url, video: true)
                keep(frameJpeg, url: thumbUrl, video: false)
                return PollMediaRef(url: url, key: sealed.key.base64EncodedString(), video: true, thumbUrl: thumbUrl,
                                    w: Int(frame.size.width * frame.scale), h: Int(frame.size.height * frame.scale))
            }
            // Redrawn at a reasonable size: upright, nothing of the original file's metadata left.
            guard let img = UIImage(data: data) else { return nil }
            let pic = Self.scaled(img, 1600)
            guard let jpeg = pic.jpegData(compressionQuality: 0.85), let sealed = try? FileTransfer.seal(jpeg),
                  let url = await FileTransfer.upload(sealed.body, accountSk: accountSk) else { return nil }
            keep(jpeg, url: url, video: false)
            return PollMediaRef(url: url, key: sealed.key.base64EncodedString(), video: false,
                                w: Int(pic.size.width * pic.scale), h: Int(pic.size.height * pic.scale))
        }
    }

    static func scaled(_ img: UIImage, _ maxPx: CGFloat) -> UIImage {
        let w = img.size.width * img.scale, h = img.size.height * img.scale
        let f = min(1, maxPx / max(w, h, 1))
        let size = CGSize(width: max(1, (w * f).rounded()), height: max(1, (h * f).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
    }

    static func firstFrame(_ data: Data) async -> UIImage? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pollframe-" + UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (try? data.write(to: tmp)) != nil else { return nil }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: tmp))
        gen.appliesPreferredTrackTransform = true
        guard let cg = try? await gen.image(at: .zero).image else { return nil }
        return UIImage(cgImage: cg)
    }
}

// The picture of a poll's photo or video, cropped to its box, a play mark on a video.
struct PollMediaPicture: View {
    let pick: PollPick
    var playSize: CGFloat = 22
    @ObservedObject private var store = PollMediaStore.shared
    @State private var localFrame: UIImage?

    var body: some View {
        ZStack {
            Palette.surfaceBg2
            if let img = image {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                ProgressView().tint(Palette.textMuted)
            }
            if pick.isVideo && image != nil {
                Image(systemName: "play.fill").font(.system(size: playSize * 0.7)).foregroundStyle(.white)
                    .frame(width: playSize + 10, height: playSize + 10).background(Circle().fill(Color.black.opacity(0.55)))
            }
        }
        .clipped()
        .task(id: store.tick) {
            if case .remote(let r) = pick, store.local(r.shownUrl) == nil { store.fetch(r.shownUrl, key: r.key) }
            if case .local(let d, let video) = pick, localFrame == nil {
                localFrame = video ? await PollMediaStore.firstFrame(d) : UIImage(data: d).map { PollMediaStore.scaled($0, 640) }
            }
        }
    }

    private var image: UIImage? {
        switch pick {
        case .local: return localFrame
        case .remote(let r):
            _ = store.tick
            return store.local(r.shownUrl).flatMap { UIImage(contentsOfFile: $0.path) }
        }
    }
}

// Full screen, the poll's photo or video; nothing to save or share (Android PollMediaViewer).
struct PollMediaFullScreen: View {
    let ref: PollMediaRef
    let onClose: () -> Void
    @ObservedObject private var store = PollMediaStore.shared
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if let u = store.local(ref.url, video: ref.video) {
                MediaViewer(url: u, isVideo: ref.video, onClose: onClose)
            } else {
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                Button(action: onClose) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(.white).frame(width: 48, height: 48)
                }
                .padding(8)
            }
        }
        .task(id: store.tick) { store.fetch(ref.url, key: ref.key, video: ref.video) }
    }
}

// On the creation page: the paperclip, or the picked photo/video with a cross to take it away.
struct PollAttachSlot: View {
    @Binding var pick: PollPick?
    var enabled = true
    @State private var item: PhotosPickerItem?
    var body: some View {
        if let p = pick {
            ZStack(alignment: .topTrailing) {
                PollMediaPicture(pick: p, playSize: 14).frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 8))
                if enabled {
                    Button { pick = nil } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 20, height: 20).background(Circle().fill(Color.black.opacity(0.7)))
                    }
                    .buttonStyle(.plain).offset(x: 6, y: -6)
                }
            }
            .padding(.leading, 6)
        } else if enabled {
            PhotosPicker(selection: $item, matching: .any(of: [.images, .videos])) {
                Image(systemName: "paperclip").font(.system(size: 18)).foregroundStyle(Palette.textMuted).frame(width: 40, height: 40)
            }
            .accessibilityLabel(Text("Attach"))
            .onChange(of: item) { _, it in
                guard let it else { return }
                item = nil
                Task {
                    guard let x = await loadPicked(it) else { return }
                    pick = .local(x.0, video: x.2.hasPrefix("video/"))
                }
            }
        }
    }
}
