import SwiftUI
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers

// Sending files and voice messages, as Android's sendFileMessage / sendVoiceFileMessage: the file
// encrypted and uploaded first (FileTransfer), then its fields inside the Signal session and
// "hasFile": true on the envelope.
extension Messenger {
    @discardableResult
    static func sendFile(_ fields: [String: Any], to alias: String, myId: String, myPubkeyHex: String, privkey: Data,
                         store: FileKeyValueStore, relays: RelayPool, messageId: String, ts: Int64,
                         replyTo: String? = nil, ttl: Int64? = nil) async throws -> Int {
        if LinkEngine.isLink(alias) {
            var inner = fields
            inner["id"] = messageId; inner["ts"] = ts
            if let ttl { inner["ttl"] = ttl }
            if let replyTo { inner["replyTo"] = replyTo }
            guard await LinkEngine.shared.send(alias, inner: inner) else { throw Failure.notPublished }
            return 1
        }
        let encrypted = try await signalEncrypt(jsonString(fields), to: alias, myId: myId, store: store, relays: relays)
        var payload: [String: Any] = [
            "from": myId, "to": alias, "encrypted": encrypted, "id": messageId, "ts": ts, "type": "message",
            "nokey": true, "sent": false, "hasFile": true, "allowReceipts": AccountSpace.current.defaults.bool(forKey: "coura.pref.readReceipts"),
        ]
        if let replyTo { payload["replyTo"] = replyTo }
        if let ttl { payload["ttl"] = ttl }
        return try await sendPayload(payload, to: alias, myPubkeyHex: myPubkeyHex, privkey: privkey, relays: relays)
    }
}

enum FileSender {
    // A picked file as an attachment, its local copy kept under the message id: kind, size and,
    // for a photo or a video, its dimensions (and a video's or an audio file's duration).
    // Settings → Chats → Media quality (Android MediaQuality): Standard (default) or High quality
    // makes photos and videos lighter; Original sends them as they are, as does keeping their metadata
    // (a smaller copy would not be the original that setting is for) and a file picked through "Files".
    struct Quality { let side: CGFloat; let jpeg: CGFloat; let maxBytes: Int; let shortSide: CGFloat; let bitrate: Float; let preset: String }
    static func quality(original: Bool) -> Quality? {
        let d = AccountSpace.current.defaults
        guard !original, d.object(forKey: "coura.pref.stripMetadata") as? Bool ?? true else { return nil }
        switch d.string(forKey: ChatPrefs.qualityKey) ?? "standard" {
        case "original": return nil
        case "high", "hd": return Quality(side: 2560, jpeg: 0.85, maxBytes: 1_500_000, shortSide: 1080, bitrate: 5_000_000, preset: AVAssetExportPreset1920x1080)
        default: return Quality(side: 1600, jpeg: 0.80, maxBytes: 500_000, shortSide: 720, bitrate: 2_000_000, preset: AVAssetExportPreset1280x720)
        }
    }

    static func prepare(_ data: Data, name: String, mime: String, id: String, voiceSeconds: Int? = nil, original: Bool = false) async -> Attachment? {
        // The kept copy and the encrypted one coexist while it goes out (Android
        // hasEnoughDiskSpaceForSend): checked first, to fail cleanly rather than mid-write.
        if let free = try? FileTransfer.mediaDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < Int64(Double(data.count) * 2.4) + 50_000_000 {
            await MainActor.run { Toast.shared.show(String(localized: "Not enough storage space to send this file", bundle: AppLanguage.bundle)) }
            return nil
        }
        // Privacy → Remove metadata: location, date, phone model go before anything leaves.
        var data = data, name = name, mime = mime
        if voiceSeconds == nil, AccountSpace.current.defaults.object(forKey: "coura.pref.stripMetadata") as? Bool ?? true {
            let q = quality(original: original)
            if mime.hasPrefix("image/"), mime != "image/gif", let clean = stripImage(data, quality: q) {
                data = clean; mime = "image/jpeg"
                name = ((name as NSString).deletingPathExtension) + ".jpg"
            } else if mime.hasPrefix("video/"), let clean = await stripVideo(data, quality: q) {
                data = clean; mime = "video/mp4"
                name = ((name as NSString).deletingPathExtension) + ".mp4"
            } else if (mime.hasPrefix("image/") && mime != "image/gif") || mime.hasPrefix("video/") {
                // Could not be cleaned: not sent, rather than leak its position (Android Result.Failed).
                await MainActor.run { Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)) }
                return nil
            }
        }
        let ext = (name as NSString).pathExtension
        guard let local = FileTransfer.store(data, id: id, ext: ext) else { return nil }
        var a = Attachment(kind: voiceSeconds != nil ? "audio" : Attachment.kindOf(mime: mime), name: name, mime: mime,
                           size: Int64(data.count), url: nil, key: nil, inline: nil, local: local,
                           duration: voiceSeconds, width: nil, height: nil)
        switch a.kind {
        case "image":
            if let img = UIImage(data: data) {
                a.width = Int(img.size.width * img.scale); a.height = Int(img.size.height * img.scale)
                a.thumb = Thumb.tiny(img)
            }
        case "video", "audiofile":
            let asset = AVURLAsset(url: FileTransfer.url(local))
            if let d = try? await asset.load(.duration) { a.duration = max(1, Int(d.seconds.rounded())) }
            if a.kind == "video", let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize), let t = try? await track.load(.preferredTransform) {
                let r = size.applying(t)
                a.width = Int(abs(r.width)); a.height = Int(abs(r.height))
                // Its first frame as the tiny preview (Android extractOrientedVideoFrame).
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 192, height: 192)
                if let frame = try? await gen.image(at: .zero).image { a.thumb = Thumb.tiny(UIImage(cgImage: frame)) }
            }
        default: break
        }
        return a
    }

    // The photo redrawn: only its pixels remain (no EXIF, GPS or maker notes), orientation applied.
    // Redrawn without its metadata; lighter at the chosen quality unless already small enough.
    static func stripImage(_ data: Data, quality q: Quality? = nil) -> Data? {
        guard let img = UIImage(data: data) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let full = CGSize(width: img.size.width * img.scale, height: img.size.height * img.scale)
        var size = full
        var jpeg: CGFloat = 0.92
        if let q, max(full.width, full.height) > q.side || data.count > q.maxBytes {
            let s = min(1, q.side / max(full.width, full.height))
            size = CGSize(width: max(1, (full.width * s).rounded()), height: max(1, (full.height * s).rounded()))
            jpeg = q.jpeg
        }
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        return drawn.jpegData(compressionQuality: jpeg)
    }

    // The video re-wrapped without its metadata (location, device, dates), streams untouched.
    static func stripVideo(_ data: Data, quality q: Quality? = nil) async -> Data? {
        let dir = FileManager.default.temporaryDirectory
        let inURL = dir.appendingPathComponent("strip_in_" + UUID().uuidString + ".mov")
        let outURL = dir.appendingPathComponent("strip_out_" + UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: inURL); try? FileManager.default.removeItem(at: outURL) }
        guard (try? data.write(to: inURL)) != nil else { return nil }
        let asset = AVURLAsset(url: inURL)
        // Re-encoded at the chosen quality when larger or heavier than it; otherwise the streams stay untouched.
        var preset = AVAssetExportPresetPassthrough
        if let q, let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize), let rate = try? await track.load(.estimatedDataRate),
           min(abs(size.width), abs(size.height)) > q.shortSide || rate > q.bitrate * 1.25 {
            preset = q.preset
        }
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { return nil }
        export.outputURL = outURL
        export.outputFileType = .mp4
        export.metadata = []
        export.metadataItemFilter = .forSharing()
        await export.export()
        guard export.status == .completed else { return nil }
        return try? Data(contentsOf: outURL)
    }

    // Encrypts and uploads; the attachment with its address and key, nil when no server took it.
    static func upload(_ a: Attachment, accountSk: Data, progressId: String? = nil) async -> Attachment? {
        guard let local = a.localURL, let data = try? Data(contentsOf: local),
              let sealed = try? FileTransfer.seal(data),
              let url = await FileTransfer.upload(sealed.body, accountSk: accountSk, progressId: progressId) else {
            if let progressId { await MainActor.run { UploadProgress.shared.done(progressId) } }
            return nil
        }
        if let progressId { await MainActor.run { UploadProgress.shared.done(progressId) } }
        var out = a
        out.url = url
        out.key = sealed.key.base64EncodedString()
        return out
    }

    static func mime(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}

// The voice recorder (Android VoiceRecorder): AAC in ADTS ("voice.aac", audio/aac), 44.1 kHz,
// 96 kbit/s, mono; pause and resume. As Android, no voice is ever written in clear, not even while
// it is being recorded: the microphone's sound is encoded as it arrives and kept in memory only,
// then sealed like any other file once sent.
@MainActor
final class VoiceRecorder: ObservableObject {
    @Published var seconds = 0
    @Published var paused = false
    private var engine: AVAudioEngine?
    private var stream: AACStream?
    private var timer: Timer?

    // Asks for the microphone once; false when it is refused.
    static func permission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    func start() -> Bool {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let stream = AACStream(input: format) else { return false }
        // Built outside the main actor: it is called on the audio thread.
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: Self.tap(stream))
        do { try engine.start() } catch { input.removeTap(onBus: 0); return false }
        self.engine = engine
        self.stream = stream
        seconds = 0; paused = false
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.paused else { return }
                self.seconds += 1
            }
        }
        return true
    }

    nonisolated private static func tap(_ stream: AACStream) -> AVAudioNodeTapBlock {
        { buffer, _ in stream.feed(buffer) }
    }

    func togglePause() {
        guard let stream else { return }
        paused.toggle()
        stream.paused = paused
    }

    private func finish() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop(); engine = nil
        timer?.invalidate(); timer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func cancel() {
        finish()
        stream?.discard(); stream = nil
    }

    // The recording and its length; nil under a second (Android sends from 1 s).
    func stop() -> (Data, Int)? {
        finish()
        let data = stream?.finish() ?? Data()
        stream = nil
        guard seconds >= 1, !data.isEmpty else { return nil }
        return (data, seconds)
    }
}

// Microphone buffers encoded to AAC as they come, each packet with its ADTS header, in memory only.
// Fed from the audio thread, read on the main one: guarded by a lock.
final class AACStream: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: AVAudioConverter
    private let output: AVAudioFormat
    private var data = Data()
    private var _paused = false
    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _paused }
        set { lock.lock(); _paused = newValue; lock.unlock() }
    }

    init?(input: AVAudioFormat) {
        var desc = AudioStreamBasicDescription(mSampleRate: 44100, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
                                               mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let out = AVAudioFormat(streamDescription: &desc), let c = AVAudioConverter(from: input, to: out) else { return nil }
        c.bitRate = 96000
        converter = c
        output = out
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard !_paused else { return }
        convert(buffer, end: false)
    }

    func finish() -> Data {
        lock.lock(); defer { lock.unlock() }
        convert(nil, end: true)
        let d = data
        data = Data()
        return d
    }

    func discard() {
        lock.lock(); data = Data(); lock.unlock()
    }

    // Called under the lock.
    private func convert(_ buffer: AVAudioPCMBuffer?, end: Bool) {
        var given = false
        while true {
            let out = AVAudioCompressedBuffer(format: output, packetCapacity: 16, maximumPacketSize: max(converter.maximumOutputPacketSize, 1536))
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if let buffer, !given { given = true; inputStatus.pointee = .haveData; return buffer }
                inputStatus.pointee = end ? .endOfStream : .noDataNow
                return nil
            }
            append(out)
            if status != .haveData || out.packetCount == 0 { break }
        }
    }

    private func append(_ out: AVAudioCompressedBuffer) {
        guard let descs = out.packetDescriptions else { return }
        let bytes = out.data.assumingMemoryBound(to: UInt8.self)
        for i in 0..<Int(out.packetCount) {
            let d = descs[i]
            let size = Int(d.mDataByteSize)
            guard size > 0 else { continue }
            data.append(Self.adts(size))
            data.append(bytes + Int(d.mStartOffset), count: size)
        }
    }

    // ADTS header for one AAC-LC packet, 44.1 kHz (index 4), mono, no CRC.
    private static func adts(_ size: Int) -> Data {
        let full = size + 7
        return Data([0xFF, 0xF1, UInt8((1 << 6) | (4 << 2)), UInt8((1 << 6) | ((full >> 11) & 0x3)),
                     UInt8((full >> 3) & 0xFF), UInt8(((full & 0x7) << 5) | 0x1F), 0xFC])
    }
}

// The five red bars that move while recording (Android VoiceInputBar).
struct RecordingWave: View {
    var paused = false
    private let delays: [Double] = [0, 0.15, 0.3, 0.1, 0.25]
    private let heights: [CGFloat] = [10, 16, 10, 18, 12]
    @State private var up = false
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2).fill(Color(hex: 0xef4444))
                    .frame(width: 3, height: up && !paused ? heights[i] : heights[i] * 0.5)
                    .animation(paused ? .default : .easeInOut(duration: 0.8).repeatForever().delay(delays[i]), value: up)
            }
        }
        .frame(height: 18)
        .onAppear { up = true }
    }
}

// "‹ Slide to cancel": follows the finger to the left, fading, red near the cancel point.
struct VoiceSlideHint: View {
    let dragX: CGFloat
    var body: some View {
        // "Release to send", then "< Slide to cancel" once the finger goes left (Android).
        HStack(spacing: 4) {
            Text(LocalizedStringKey(dragX < -40 ? "< Slide to cancel" : "Release to send")).font(roboto(11)).lineLimit(1)
                .foregroundStyle(dragX < -40 ? Color(hex: 0xef4444) : Palette.textMuted)
                .frame(maxWidth: .infinity)
            Image(systemName: "arrow.left").font(.system(size: 11)).foregroundStyle(Palette.textMuted)
        }
        .offset(x: dragX).opacity(min(1, max(0.35, 1 + dragX / 160)))
        .frame(maxWidth: .infinity)
    }
}

// Android's attachment sheet: Gallery, Files, Camera, Poll, on a dimmed screen.
struct AttachSheet: View {
    let onPick: (String) -> Void
    let onClose: () -> Void
    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 2).fill(Palette.border).frame(width: 36, height: 4)
                Spacer().frame(height: 20)
                HStack {
                    option("gallery", "mo_image", "Gallery", 0x5e86fa)
                    option("files", "mo_insert_drive_file", "Files", 0x8b5cf6)
                    option("camera", "mo_photo_camera", "Camera", 0x00a884)
                    option("poll", "mo_poll", "Poll", 0xf59e0b)
                }
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 32)
            .frame(maxWidth: .infinity)
            .background(UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20).fill(Palette.dialogBg).ignoresSafeArea(edges: .bottom))
        }
    }

    private func option(_ id: String, _ icon: String, _ label: LocalizedStringKey, _ color: UInt32) -> some View {
        Button { onPick(id) } label: {
            VStack(spacing: 8) {
                Image(icon).renderingMode(.template).resizable().frame(width: 28, height: 28)
                    .foregroundStyle(Color(hex: color))
                    .frame(width: 56, height: 56)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(hex: color).opacity(0.15)))
                Text(label).font(roboto(12)).foregroundStyle(Palette.textWhite)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("attach-" + id)
    }
}

// The camera: a photo, as Android's camera launcher (TakePicture: no video from here).
struct CameraPicker: UIViewControllerRepresentable {
    let onDone: (Data, String, String) -> Void
    let onCancel: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        p.mediaTypes = [UTType.image.identifier]
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ p: CameraPicker) { parent = p }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let url = info[.mediaURL] as? URL, let data = try? Data(contentsOf: url) {
                parent.onDone(data, "VID_\(Int(TrustedClock.now)).mp4", "video/mp4")
            } else if let img = info[.originalImage] as? UIImage, let data = img.jpegData(compressionQuality: 0.9) {
                parent.onDone(data, "IMG_\(Int(TrustedClock.now)).jpg", "image/jpeg")
            } else { parent.onCancel() }
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onCancel() }
    }
}

// 1 GB per file at most (Android FileTransferManager.MAX_FILE_SIZE). Files over it are left out as
// they are picked, and one toast counts them ("N files too large — 1 GB maximum").
@MainActor
enum FileLimit {
    static let max = 1 << 30
    private static var refused = 0
    // A file from Files: within the limit, else counted.
    static func fits(_ url: URL) -> Bool {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if size <= max { return true }
        refuse()
        return false
    }
    static func refuse() {
        refused += 1
        // One toast for the whole pick: shown shortly after the last file left out.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard refused > 0 else { return }
            let n = refused
            refused = 0
            Toast.shared.show(n == 1 ? String(localized: "File too large — 1 GB maximum", bundle: AppLanguage.bundle)
                              : String(localized: "\(n) files too large — 1 GB maximum", bundle: AppLanguage.bundle))
        }
    }
}

// A photo or a video from the gallery, as data with a name and type.
func loadPicked(_ item: PhotosPickerItem) async -> (Data, String, String)? {
    guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
    if data.count > FileLimit.max { await FileLimit.refuse(); return nil }
    let type = item.supportedContentTypes.first
    let isVideo = type?.conforms(to: .movie) == true
    let mime = type?.preferredMIMEType ?? (isVideo ? "video/mp4" : "image/jpeg")
    let ext = type?.preferredFilenameExtension ?? (isVideo ? "mp4" : "jpg")
    return (data, (isVideo ? "VID_" : "IMG_") + "\(Int(TrustedClock.now)).\(ext)", mime)
}
