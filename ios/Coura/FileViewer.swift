import SwiftUI
import AVKit
import QuickLook
import ImageIO

// What the viewer opens on: its pages and the one shown first.
struct ViewerState: Identifiable {
    let id = UUID()
    let items: [ChatStore.Message]
    let index: Int
    // A photo of an album: the album first opens as a vertical list (Android's first level), its
    // author's name over it.
    var feed = false
    var title = ""
}

// A file of a conversation, full screen inside COURA (Android FileViewer / CouraFileViewer /
// VideoPlayerScreen): photos zoom, videos play, documents (PDF, Word, Excel, text, audio) show in the
// system's preview embedded here, without its own share button. The header gives the name and the
// date, and its ⋮ menu Save, Share, Forward and Delete; the photos and videos of an album are swiped
// through (Android's carousel). canExport false (a protected channel, a room): nothing leaves.
struct FileViewer: View {
    let items: [ChatStore.Message]
    @State var index: Int
    var canExport = true
    var feed = false
    var title = ""
    var onForward: ((ChatStore.Message) -> Void)? = nil
    var onDelete: ((ChatStore.Message) -> Void)? = nil
    let onClose: () -> Void
    @State private var menu = false
    // The vertical list shown (first level); the carousel is the second.
    @State private var feedShown: Bool?
    // A tap on a photo hides the header, another shows it again (Android controlsVisible).
    @State private var controls = true
    @State private var saving: [Attachment]?
    @State private var sharing: URL?

    private var current: ChatStore.Message? { items.indices.contains(index) ? items[index] : items.first }

    var body: some View {
        if feedShown ?? feed {
            AlbumFeed(items: items, start: index, title: title, canExport: canExport,
                      onOpen: { i in index = i; feedShown = false }, onClose: onClose)
        } else {
            carousel
        }
    }

    // Back from the carousel: to the list when it came from it, else closed.
    private func back() { if feed { feedShown = true } else { onClose() } }

    private var carousel: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            TabView(selection: $index) {
                ForEach(items.indices, id: \.self) { i in
                    page(items[i]).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: items.count > 1 ? .automatic : .never))
            .ignoresSafeArea(edges: .bottom)
            if controls { header }
            if menu, let m = current {
                DropdownMenuView(items: menuItems(m), top: 56, danger: ["delete"], onClose: { menu = false }) { id in
                    menu = false
                    act(id, m)
                }
            }
            if let files = saving { SaveFilesSheet(files: files) { saving = nil } }
        }
        .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
            if let sharing { ActivityView(items: [sharing]).presentationDetents([.medium, .large]) }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Button(action: back) {
                Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(.white).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("viewerClose")
            VStack(alignment: .leading, spacing: 1) {
                // Who sent it (Android): "You" or their name; the file's name when nobody is given.
                Text(title.isEmpty ? (current?.file?.name ?? "") : title).font(roboto(15, .semibold)).foregroundStyle(.white).lineLimit(1)
                if let m = current {
                    Text(dayLabelText(m.ts) + " · " + timeText(m.ts) + (items.count > 1 ? " · \(index + 1)/\(items.count)" : ""))
                        .font(roboto(12)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            // Save at hand (Android), hidden while the menu is open so ⋮ does not move.
            if let m = current, menuItems(m).contains(where: { $0.id == "save" }) {
                Button { act("save", m) } label: {
                    Image("coura_save").renderingMode(.template).resizable().scaledToFit().frame(width: 22, height: 22)
                        .foregroundStyle(.white).frame(width: 48, height: 48)
                }
                .opacity(menu ? 0 : 1).disabled(menu)
                .accessibilityIdentifier("viewerSave")
            }
            if let m = current, !menuItems(m).isEmpty {
                Button { menu = true } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("viewerMenu")
            }
        }
        .padding(.horizontal, 4)
        .background(LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea(edges: .top))
    }

    private func timeText(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.locale = AppLanguage.locale
        f.timeStyle = .short; f.dateStyle = .none
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    private func menuItems(_ m: ChatStore.Message) -> [(id: String, label: String)] {
        var out: [(id: String, label: String)] = []
        let exportable = canExport && m.file?.viewOnce != true && m.file?.isVoice != true
        if exportable { out += [("save", "Save"), ("share", "Share")] }
        if exportable && onForward != nil { out.append(("forward", "Forward")) }
        if onDelete != nil { out.append(("delete", "Delete")) }
        return out
    }

    private func act(_ id: String, _ m: ChatStore.Message) {
        guard let f = m.file else { return }
        switch id {
        case "save": saving = [f]
        case "share": if let u = f.localURL { sharing = Self.namedCopy(u, name: f.name) }
        case "forward": onForward?(m)
        case "delete": onDelete?(m)
        default: break
        }
    }

    @ViewBuilder private func page(_ m: ChatStore.Message) -> some View {
        if let f = m.file, let url = f.localURL, FileManager.default.fileExists(atPath: url.path) {
            switch f.kind {
            case "image": ZoomableImage(url: url, onTap: { withAnimation(.easeInOut(duration: 0.2)) { controls.toggle() } })
            case "video": VideoPage(url: url)
            default:
                let named = Self.namedCopy(url, name: f.name)
                if QLPreviewController.canPreview(named as NSURL) {
                    QuickLookPage(url: named)
                } else {
                    // A type the system cannot show (Android UnsupportedPreview).
                    VStack(spacing: 0) {
                        Image(systemName: "doc").font(.system(size: 50)).foregroundStyle(Palette.textMuted)
                        Text("No preview available for this file type").font(roboto(14)).foregroundStyle(Palette.textMuted).padding(.top, 16)
                        Text(f.name).font(roboto(12)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                    }
                    .padding(24)
                }
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "doc").font(.system(size: 40)).foregroundStyle(.white.opacity(0.6))
                Text("File not available").font(roboto(15)).foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    // The file under its own name (the system preview and other apps read the type from it), in the
    // temporary folder cleared with the opened copies.
    static func namedCopy(_ url: URL, name: String) -> URL {
        let clean = name.replacingOccurrences(of: "/", with: "_")
        guard !clean.isEmpty, clean != url.lastPathComponent else { return url }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opened").appendingPathComponent("named-" + String(url.path.hashValue, radix: 16))
        let out = dir.appendingPathComponent(clean)
        if FileManager.default.fileExists(atPath: out.path) { return out }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try? FileManager.default.copyItem(at: url, to: out)) != nil ? out : url
    }
}

// An album's first level (Android MediaVerticalFeedViewer): its photos and videos full width, one
// under the other; a tap opens the carousel there. Top bar: back, the author and "N photos", Save
// (the one on screen) and ⋮ with Save; nothing to save when nothing may leave.
private struct AlbumFeed: View {
    let items: [ChatStore.Message]
    let start: Int
    let title: String
    let canExport: Bool
    let onOpen: (Int) -> Void
    let onClose: () -> Void
    @State private var visible: Set<Int> = []
    @State private var menu = false
    @State private var saving: [Attachment]?

    private var current: Int { visible.min() ?? start }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(items.indices, id: \.self) { i in
                            AlbumFeedRow(message: items[i])
                                .id(i)
                                .contentShape(Rectangle())
                                .onTapGesture { onOpen(i) }
                                .onAppear { visible.insert(i) }
                                .onDisappear { visible.remove(i) }
                        }
                    }
                    .padding(.top, 60)
                }
                .onAppear { proxy.scrollTo(start, anchor: .top) }
            }
            HStack(spacing: 0) {
                Button(action: onClose) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(.white).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("feedClose")
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(roboto(15, .semibold)).foregroundStyle(.white).lineLimit(1)
                    Text(String(localized: "\(items.count) photos", bundle: AppLanguage.bundle)).font(roboto(12)).foregroundStyle(.white.opacity(0.7))
                }
                Spacer(minLength: 8)
                if canExport {
                    // Hidden while the menu is open, kept in place so ⋮ does not move (Android).
                    Button { save() } label: {
                        Image("coura_save").renderingMode(.template).resizable().scaledToFit().frame(width: 22, height: 22)
                            .foregroundStyle(.white).frame(width: 48, height: 48)
                    }
                    .opacity(menu ? 0 : 1).disabled(menu)
                    Button { menu = true } label: {
                        Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white).frame(width: 48, height: 48)
                    }
                }
            }
            .padding(.horizontal, 4)
            .background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea(edges: .top))
            if menu {
                DropdownMenuView(items: [(id: "save", label: "Save")], top: 56, onClose: { menu = false }) { _ in
                    menu = false
                    save()
                }
            }
            if let files = saving { SaveFilesSheet(files: files) { saving = nil } }
        }
    }

    private func save() {
        guard items.indices.contains(current), let f = items[current].file else { return }
        saving = [f]
    }
}

// One photo or video of the list, full width at its own shape; a video shows its first image and ▶.
private struct AlbumFeedRow: View {
    let message: ChatStore.Message
    @State private var image: UIImage?
    var body: some View {
        let f = message.file
        let isVideo = f?.kind == "video"
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity)
            } else {
                Image(systemName: "photo").font(.system(size: 44)).foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity).frame(height: 300)
            }
            if isVideo {
                Image(systemName: "play.fill").font(.system(size: 30)).foregroundStyle(.white)
                    .frame(width: 56, height: 56).background(Circle().fill(Color.black.opacity(0.38)))
            }
        }
        .task(id: f?.local) {
            guard let url = f?.localURL, FileManager.default.fileExists(atPath: url.path) else { return }
            image = await Task.detached { () -> UIImage? in
                if isVideo {
                    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    gen.appliesPreferredTrackTransform = true
                    gen.maximumSize = CGSize(width: 1400, height: 1400)
                    return (try? gen.copyCGImage(at: .zero, actualTime: nil)).map { UIImage(cgImage: $0) }
                }
                return UIImage(contentsOfFile: url.path)?.preparingThumbnail(of: CGSize(width: 1400, height: 1400))
            }.value
        }
    }
}

// A photo that zooms with two fingers and a double tap.
private struct ZoomableImage: View {
    let url: URL
    var onTap: () -> Void = {}
    @State private var image: UIImage?
    @State private var unreadable = false
    @State private var zoom: CGFloat = 1
    @State private var last: CGFloat = 1
    var body: some View {
        Group {
            if unreadable {
                // Could not be decoded (Android UnsupportedPreview), rather than a spinner forever.
                VStack(spacing: 12) {
                    Image(systemName: "photo").font(.system(size: 40)).foregroundStyle(.white.opacity(0.6))
                    Text("No preview available for this file type").font(roboto(14)).foregroundStyle(.white.opacity(0.8))
                }
                .onTapGesture { onTap() }
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit().scaleEffect(zoom)
                    .gesture(MagnificationGesture()
                        .onChanged { zoom = max(1, last * $0) }
                        .onEnded { _ in last = zoom; if zoom < 1.05 { withAnimation { zoom = 1; last = 1 } } })
                    .onTapGesture(count: 2) { withAnimation { zoom = zoom > 1 ? 1 : 2.5; last = zoom } }
                    .onTapGesture(count: 1) { onTap() }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            // At most twice the screen's size (Android decodeForScreen): a 12 MP photo decoded whole
            // is ~48 MB for nothing the screen can show. The EXIF orientation is applied.
            let screen = UIScreen.main.bounds.size, scale = UIScreen.main.scale
            let maxPixels = max(screen.width, screen.height) * scale * 2
            let decoded = await Task.detached { Self.decode(url, maxPixels: maxPixels) }.value
            image = decoded
            unreadable = decoded == nil
        }
    }

    nonisolated private static func decode(_ url: URL, maxPixels: CGFloat) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixels),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// A video, paused when swiped away.
private struct VideoPage: View {
    let url: URL
    @State private var player: AVPlayer?
    var body: some View {
        Group {
            if let player { VideoPlayer(player: player) } else { Color.black }
        }
        .onAppear { if player == nil { player = AVPlayer(url: url) } }
        .onDisappear { player?.pause() }
    }
}

// The system preview (QLPreviewController) as a plain child view: without a navigation bar of its
// own there is no share button, the file stays inside COURA.
struct QuickLookPage: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> UIViewController {
        let host = UIViewController()
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        host.addChild(ql)
        ql.view.frame = host.view.bounds
        ql.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.addSubview(ql.view)
        ql.didMove(toParent: host)
        host.view.backgroundColor = .black
        return host
    }
    func updateUIViewController(_ vc: UIViewController, context: Context) {
        guard context.coordinator.url != url, let ql = vc.children.first as? QLPreviewController else { return }
        context.coordinator.url = url
        ql.reloadData()
    }
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

// What Share and Forward of a selection take (Android ChatScreen onShare / onForward): a view-once
// message never leaves (a toast says so); Share sends the downloaded files, voice messages excepted,
// else the texts.
@MainActor
enum SelectionExport {
    static func shareable(_ msgs: [(text: String, file: Attachment?)]) -> [Any]? {
        if msgs.contains(where: { $0.file?.viewOnce == true }) { Toast.shared.show("⚠ View-once messages can't be shared") }
        let kept = msgs.filter { $0.file?.viewOnce != true }
        let files: [Any] = kept.compactMap { m in
            guard let f = m.file, !f.isVoice, let u = f.localURL, FileManager.default.fileExists(atPath: u.path) else { return nil }
            return FileViewer.namedCopy(u, name: f.name)
        }
        if !files.isEmpty { return files }
        let text = kept.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
        return text.isEmpty ? nil : [text]
    }

    static func forwardable(_ msgs: [(text: String, file: Attachment?)]) -> [ForwardItem]? {
        if msgs.contains(where: { $0.file?.viewOnce == true }) { Toast.shared.show("⚠ View-once messages can't be forwarded") }
        let items = msgs.filter { $0.file?.viewOnce != true }.map { ForwardItem(text: $0.text, file: $0.file) }
        return items.isEmpty ? nil : items
    }
}

// A file just decrypted from a .coura: shown here, its Save giving back the original unencrypted.
struct DecryptedFileViewer: View {
    let url: URL
    let onClose: () -> Void
    @State private var exporting = false
    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            QuickLookPage(url: url).ignoresSafeArea(edges: .bottom).padding(.top, 56)
            HStack(spacing: 0) {
                Button(action: onClose) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(.white).frame(width: 48, height: 48)
                }
                Text(url.lastPathComponent).font(roboto(15, .semibold)).foregroundStyle(.white).lineLimit(1)
                Spacer(minLength: 8)
                Button { exporting = true } label: {
                    Image("coura_save").renderingMode(.template).resizable().scaledToFit().frame(width: 22, height: 22)
                        .foregroundStyle(.white).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("decryptedSave")
            }
            .padding(.horizontal, 4)
            .background(Color.black)
        }
        .fileExporter(isPresented: $exporting, document: FileDoc(url: url), contentType: .data, defaultFilename: url.lastPathComponent) { r in
            switch r {
            case .success: Toast.shared.show("File saved without encryption.")
            case .failure(let e):
                // Cancelled by the user: nothing failed.
                if (e as? CocoaError)?.code != .userCancelled { Toast.shared.show("Upload failed") }
            }
        }
    }
}
