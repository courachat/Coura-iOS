import SwiftUI
import AVFoundation
import AVKit
import QuickLook
import ImageIO

// Downloads of received files (Android auto-download policy): voice messages always, photos by
// default, videos and documents when chosen in Settings → Chats → Automatic download; the rest
// on a tap. One at a time per message.
@MainActor
final class MediaDownloads: ObservableObject {
    static let shared = MediaDownloads()
    @Published private(set) var running: Set<String> = []
    @Published private(set) var failed: Set<String> = []
    // Received voice and view-once messages fetched by themselves: their bubble appears only once
    // the file is here (Android IncomingFileMessage downloads them before storing the message).
    @Published private(set) var arriving: Set<String> = []
    func hidesWhileArriving(_ id: String) -> Bool { arriving.contains(id) && running.contains(id) }
    // Share received of each running download, by whole percent (Android's "42%").
    @Published private(set) var percent: [String: Int] = [:]
    // Paused by a tap (Android PendingDownloadState): what was received is kept and the next tap
    // goes on from there.
    @Published private(set) var paused: Set<String> = []
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var resumeData: [String: Data] = [:]

    // "Starting…" until the first bytes, then "42%"; paused, "Paused · 42%".
    func progressText(_ id: String) -> String {
        if paused.contains(id) {
            return String(format: String(localized: "Paused · %lld%%", bundle: AppLanguage.bundle), percent[id] ?? 0)
        }
        guard let p = percent[id], p > 0 else { return String(localized: "Starting…", bundle: AppLanguage.bundle) }
        return "\(p)%"
    }

    // Over a photo or a video (Android PendingMediaFrames): "42% · Paused" when paused.
    func mediaText(_ id: String) -> String {
        if paused.contains(id) {
            return String(format: String(localized: "%lld%% · Paused", bundle: AppLanguage.bundle), percent[id] ?? 0)
        }
        return progressText(id)
    }

    private func pause(_ id: String) {
        guard let t = tasks.removeValue(forKey: id) else { return }
        paused.insert(id)
        running.remove(id)
        t.cancel { data in
            Task { @MainActor in if let data { MediaDownloads.shared.resumeData[id] = data } }
        }
    }

    // One download, resumable: from where a pause left it when the server allows it.
    private func download(_ url: String, id: String, estimate: Int64) async -> Data? {
        if let d = await downloadOnce(url, id: id, estimate: estimate) { return d }
        // Paused meanwhile: nothing failed. Otherwise the other built-in servers, by the file's hash.
        if paused.contains(id) { return nil }
        for other in FileTransfer.fallbacks(url) { if let d = await FileTransfer.download(other) { return d } }
        return nil
    }

    private func downloadOnce(_ url: String, id: String, estimate: Int64) async -> Data? {
        // Never a server on this phone's network, nor where a redirect leads (Android's DNS guard).
        guard !Net.blocked, let u = URL(string: url), u.scheme == "https", let host = u.host, await LinkPreview.safeHost(host) else { return nil }
        final class Watch: @unchecked Sendable { var observation: NSKeyValueObservation? }
        let watch = Watch()
        let resume = resumeData.removeValue(forKey: id)
        return await withCheckedContinuation { cont in
            let handler: @Sendable (URL?, URLResponse?, Error?) -> Void = { file, resp, _ in
                watch.observation?.invalidate()
                let ok = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true
                cont.resume(returning: ok ? file.flatMap { try? Data(contentsOf: $0) } : nil)
            }
            let task = resume.map { Net.session.downloadTask(withResumeData: $0, completionHandler: handler) }
                ?? Net.session.downloadTask(with: u, completionHandler: handler)
            task.delegate = LinkPreview.RedirectGuard()
            // Against the server's length, else the sender's size as it travels (encrypted, base64:
            // about 1.4×, Android ENVELOPE_SIZE_RATIO), so the ring moves even without a
            // Content-Length; never above 100%.
            watch.observation = task.progress.observe(\.completedUnitCount) { [weak task] p, _ in
                let server = task?.countOfBytesExpectedToReceive ?? -1
                let total = server > 0 ? Double(server) : Double(estimate) * 1.4
                guard total > 0 else { return }
                let v = min(100, Int(Double(p.completedUnitCount) / total * 100))
                Task { @MainActor in if MediaDownloads.shared.percent[id] != v && MediaDownloads.shared.running.contains(id) { MediaDownloads.shared.percent[id] = v } }
            }
            tasks[id] = task
            task.resume()
        }
    }

    static func autoDownload(_ f: Attachment, message id: String, peer: String, chats: ChatStore) {
        autoDownload(f, message: id, waitKey: "d|" + peer + "|" + id) { done in chats.setFile(done, message: id, peer: peer) }
    }

    static func autoDownload(_ f: Attachment, message id: String, group gid: String, groups: GroupStore) {
        autoDownload(f, message: id, waitKey: "g|" + gid + "|" + id) { done in groups.setFile(done, message: id, group: gid) }
    }

    // waitKey: where the message is ("d|peer|id" or "g|group|id"), kept on the account's waiting
    // list while it waits for Wi-Fi (Android AutoDownloadPolicy.addWaiting "d:" / "g:").
    static func autoDownload(_ f: Attachment, message id: String, waitKey: String? = nil, save: @escaping (Attachment) -> Void) {
        let d = AccountSpace.current.defaults
        let on: (String, Bool) -> Bool = { k, def in d.object(forKey: "coura.pref." + k) as? Bool ?? def }
        let wanted: Bool
        switch f.kind {
        case "audio": wanted = true
        case "image": wanted = on("autoDlPhotos", true)
        case "video": wanted = on("autoDlVideos", false)
        default: wanted = on("autoDlDocs", false)
        }
        // A voice message must play at once, a view-once one never sits behind a "download" bubble:
        // both always come (Android AutoDownloadPolicy callers).
        let always = f.isVoice || f.viewOnce == true
        guard wanted || always else { return }
        // A server the sender chose (not built-in, not mine) would see who fetches and when: a tap first
        // (Android isAutoDownloadHost).
        if let u = f.url, !FileTransfer.isAutoDownloadHost(u) { return }
        // "Use mobile data" off: on mobile data the file waits for Wi-Fi (Android WAIT_WIFI), in
        // the account it came for.
        if !always {
            // Below 500 MB free nothing comes by itself: a contact sending large files in a loop cannot
            // fill the phone; the bubble stays one tap away (Android MIN_FREE_SPACE).
            let free = (try? FileTransfer.mediaDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? .max
            if free - max(f.size, 0) < 500 * 1024 * 1024 { return }
        }
        if !always && !on("autoDlMobile", true) && NetworkStatus.shared.expensive {
            if let waitKey { addWaiting(waitKey) }
            return
        }
        shared.fetch(f, message: id, auto: true, save: save)
    }

    // Files held back on mobile data, per account and kept across restarts (Android
    // WaitingDownloads): fetched once on Wi-Fi, the settings read again then, so a type turned off
    // meanwhile, a phone short on space or mobile data again leaves the file to a tap.
    static let waitingKey = "coura.waitingWifi"
    static func addWaiting(_ key: String) {
        let d = AccountSpace.current.defaults
        var list = d.stringArray(forKey: waitingKey) ?? []
        guard !list.contains(key) else { return }
        list.append(key)
        d.set(Array(list.suffix(1000)), forKey: waitingKey)
    }

    // On a move to Wi-Fi, and at launch when already on it: every account, never only the one on screen.
    static func catchUp() {
        guard !NetworkStatus.shared.expensive, NetworkStatus.shared.online else { return }
        for session in Accounts.shared.all where session.account.hasAccount {
            let d = session.space.defaults
            let list = d.stringArray(forKey: waitingKey) ?? []
            guard !list.isEmpty else { continue }
            d.removeObject(forKey: waitingKey)
            session.space.run {
                for key in list {
                    let parts = key.split(separator: "|", maxSplits: 2).map(String.init)
                    guard parts.count == 3 else { continue }
                    let (place, mid) = (parts[1], parts[2])
                    if parts[0] == "d", let f = session.chats.message(mid, peer: place)?.file, f.local == nil {
                        autoDownload(f, message: mid, peer: place, chats: session.chats)
                    } else if parts[0] == "g", let f = session.groups.message(mid, group: place)?.file, f.local == nil {
                        autoDownload(f, message: mid, group: place, groups: session.groups)
                    }
                }
            }
        }
    }

    func fetch(_ f: Attachment, message id: String, peer: String, chats: ChatStore) {
        fetch(f, message: id) { done in chats.setFile(done, message: id, peer: peer) }
    }

    // Downloads, opens and keeps a file; save stores it on its message (chat or group).
    // A tap while it downloads pauses it; auto: the automatic download, which never pauses.
    func fetch(_ f: Attachment, message id: String, auto: Bool = false, save: @escaping (Attachment) -> Void) {
        if running.contains(id) { if !auto { pause(id) }; return }
        guard f.local == nil, let keyB64 = f.key, let key = Data(base64Encoded: keyB64) else { return }
        if !paused.contains(id) { percent[id] = nil }
        running.insert(id); failed.remove(id); paused.remove(id)
        if auto && (f.isVoice || f.viewOnce == true) { arriving.insert(id) }
        Task {
            defer { arriving.remove(id) }
            var body: Data? = nil
            if let url = f.url { body = await download(url, id: id, estimate: f.size) }
            tasks[id] = nil
            // Paused meanwhile: nothing failed, the next tap goes on.
            if paused.contains(id) { return }
            percent[id] = nil
            if body == nil, let inline = f.inline { body = Data(base64Encoded: inline) }
            let plain = body.flatMap { try? FileTransfer.open($0, key: key) }
            running.remove(id)
            guard let plain else { failed.insert(id); return }
            let ext = (f.name as NSString).pathExtension
            guard let name = FileTransfer.store(plain, id: id, ext: ext.isEmpty ? (f.isVoice ? "aac" : "") : ext) else { failed.insert(id); return }
            var done = f
            done.local = name
            save(done)
        }
    }
}

// The voice messages' player (Android VoicePlayerState): one at a time, its progress published.
// The speed chosen stays for the next ones (a phone-wide preference); a voice left halfway picks up
// where it stopped while the app is open; at its end, the next message plays when it is a voice
// message too (Android chains), whoever sent it. A received voice once played is "listened".
@MainActor
final class VoicePlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = VoicePlayer()
    @Published private(set) var playingId: String?
    @Published private(set) var isPlaying = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var current: Int = 0
    @Published var speed: Float = UserDefaults.standard.object(forKey: VoicePlayer.speedKey) as? Float ?? 1
    @Published private(set) var listenedTick = 0
    private var player: AVAudioPlayer?
    private var timer: Timer?
    // An audio file (music...) plays at normal speed and never chains to the next voice message
    // (Android's AudioFileBubbleContent has its own plain player).
    private var playingVoice = true
    private static let speedKey = "coura.voiceSpeed"
    // Where each voice was left (seconds), while the app is open: not kept on disk (one trace less).
    @Published private var positions: [String: TimeInterval] = [:]
    // Where a voice not playing was left (Android VoicePlayerState.positions): its bar and time show it.
    func saved(_ id: String) -> TimeInterval? { positions[id] }
    // The conversation on screen, in order: where the next voice message is found.
    var sequence: (() -> [ChatStore.Message])?

    // Received voices already played, per account (Android voiceListened).
    private static let listenedKey = "coura.voice.listened"
    func isListened(_ id: String) -> Bool { (AccountSpace.current.defaults.stringArray(forKey: Self.listenedKey) ?? []).contains(id) }
    private func markListened(_ id: String) {
        var l = AccountSpace.current.defaults.stringArray(forKey: Self.listenedKey) ?? []
        guard !l.contains(id) else { return }
        l.append(id)
        AccountSpace.current.defaults.set(Array(l.suffix(3000)), forKey: Self.listenedKey)
        listenedTick += 1
    }

    func toggle(_ id: String, url: URL, received: Bool = false, at fraction: Double? = nil, voice: Bool = true) {
        if playingId == id, let p = player {
            if let fraction { p.currentTime = fraction * p.duration; progress = fraction; return }
            if p.isPlaying { p.pause(); isPlaying = false } else { p.play(); isPlaying = true }
            return
        }
        stop()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard let p = try? AVAudioPlayer(contentsOf: url) else { Toast.shared.show("⚠ Couldn't play this voice message"); return }
        p.delegate = self
        p.enableRate = true
        p.rate = voice ? speed : 1
        playingVoice = voice
        // A tap on its waveform starts it there; otherwise where it was left.
        let start = fraction.map { $0 * p.duration } ?? positions[id].flatMap { $0 < p.duration - 0.5 ? $0 : nil } ?? 0
        positions[id] = nil
        if start > 0 { p.currentTime = start }
        p.play()
        player = p
        playingId = id
        isPlaying = true
        progress = p.duration > 0 ? start / p.duration : 0
        current = Int(start)
        if received { markListened(id) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let p = self.player, p.duration > 0 else { return }
                self.progress = p.currentTime / p.duration
                self.current = Int(p.currentTime)
            }
        }
    }

    // A tap or drag on a waveform: the one playing jumps there, another starts there.
    func seek(_ id: String, fraction: Double, url: URL?, received: Bool, voice: Bool = true) {
        if playingId == id, let p = player {
            p.currentTime = fraction * p.duration
            progress = fraction
            current = Int(p.currentTime)
        } else if let url {
            toggle(id, url: url, received: received, at: fraction, voice: voice)
        }
    }

    // 1× → 1.5× → 2× (Android cycleSpeed), kept for the next ones.
    func cycleSpeed() {
        speed = speed == 1 ? 1.5 : speed == 1.5 ? 2 : 1
        UserDefaults.standard.set(speed, forKey: Self.speedKey)
        if playingVoice { player?.rate = speed }
    }

    func stop() {
        if let id = playingId, let p = player {
            if p.currentTime > 0 && p.currentTime < p.duration - 0.5 { positions[id] = p.currentTime } else { positions[id] = nil }
        }
        player?.stop(); player = nil
        timer?.invalidate(); timer = nil
        playingId = nil; isPlaying = false; progress = 0; current = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            let ended = self.playingId, wasVoice = self.playingVoice
            self.positions[ended ?? ""] = nil
            self.player = nil
            self.stop()
            guard wasVoice, let ended, let next = self.next(after: ended), let url = next.file?.localURL else { return }
            self.toggle(next.id, url: url, received: !next.sent)
        }
    }

    // The message right after: a voice message, not view-once, already downloaded; anything else in
    // between stops the chain.
    private func next(after id: String) -> ChatStore.Message? {
        guard let list = sequence?(), let i = list.firstIndex(where: { $0.id == id }), i + 1 < list.count else { return nil }
        let n = list[i + 1]
        guard let f = n.file, f.isVoice, f.viewOnce != true, let u = f.localURL, FileManager.default.fileExists(atPath: u.path) else { return nil }
        return n
    }
}

// The 50 bars of a voice message, its loudness read from the file (Android's waveform).
enum Waveform {
    private static var cache: [String: [Float]] = [:]
    static func bars(for url: URL) -> [Float] {
        if let c = cache[url.path] { return c }
        guard let file = try? AVAudioFile(forReading: url),
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buf)) != nil, let ch = buf.floatChannelData?[0] else { return Array(repeating: 0.15, count: 50) }
        let n = Int(buf.frameLength), bins = 50, per = max(1, n / bins)
        var bars: [Float] = (0..<bins).map { i in
            var m: Float = 0
            let start = i * per, end = min(n, start + per)
            if start < end { for k in start..<end { m = max(m, abs(ch[k])) } }
            return m
        }
        let mx = max(bars.max() ?? 0.001, 0.001)
        bars = bars.map { min(max($0 / mx, 0.1), 1) }
        cache[url.path] = bars
        return bars
    }
}

private func fmtTime(_ s: Int) -> String { "\(s / 60):" + String(format: "%02d", s % 60) }

// A voice message (Android VoiceMessagePlayer): play/pause, the waveform with its dot, the time,
// the sender's photo on its side, the speed while playing.
struct VoiceBubble: View {
    let message: ChatStore.Message
    let file: Attachment
    var avatarId: String
    var avatarName: String
    var onDownload: () -> Void
    // A view-once voice opened full screen shows no time (Android time = "").
    var showTime = true
    @ObservedObject private var player = VoicePlayer.shared
    @ObservedObject private var downloads = MediaDownloads.shared
    @State private var bars: [Float] = Array(repeating: 0.15, count: 50)

    var body: some View {
        let sent = message.sent
        let live = player.playingId == message.id
        let savedAt = live ? nil : player.saved(message.id)
        let total = Double(file.duration ?? 0)
        let progress = live ? player.progress : savedAt.map { total > 0 ? min($0 / total, 1) : 0 } ?? 0
        let listened = message.status == "listened" || (player.listenedTick >= 0 && player.isListened(message.id))
        let fg: Color = sent ? .white : Palette.textWhite
        ZStack(alignment: .bottom) {
            HStack(spacing: 8) {
                if sent { avatarOrSpeed(live: live, fg: fg) }
                Button {
                    if let url = file.localURL { player.toggle(message.id, url: url, received: !message.sent) } else { onDownload() }
                } label: {
                    ZStack {
                        if downloads.running.contains(message.id) {
                            ProgressView().tint(fg)
                        } else {
                            Image(live && player.isPlaying ? "mi_pause" : "mi_play_arrow").renderingMode(.template).resizable()
                                .frame(width: 36, height: 36).foregroundStyle(fg)
                        }
                    }
                    .frame(width: 44, height: 44)
                }
                .accessibilityIdentifier("voicePlay")
                GeometryReader { g in
                    let n = bars.count, unit = g.size.width / CGFloat(n), w = max(unit * 0.65, 1.5)
                    let played = Int(progress * Double(n))
                    ZStack(alignment: .leading) {
                        ForEach(0..<n, id: \.self) { i in
                            let h = max(CGFloat(bars[i]) * g.size.height * 0.85, 3)
                            RoundedRectangle(cornerRadius: 1)
                                .fill(i < played ? fg.opacity(sent ? 0.95 : 0.85) : fg.opacity(sent ? 0.30 : 0.25))
                                .frame(width: w, height: h)
                                .offset(x: CGFloat(i) * unit)
                        }
                        Circle().fill(sent ? .white : Color(hex: live || listened ? 0x2196f3 : 0x4caf50))
                            .frame(width: 11, height: 11)
                            .offset(x: max(0, g.size.width * progress - 5.5))
                    }
                    .frame(height: g.size.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                        player.seek(message.id, fraction: min(max(v.location.x / g.size.width, 0), 1), url: file.localURL, received: !message.sent)
                    })
                }
                .frame(height: 32)
                if !sent { avatarOrSpeed(live: live, fg: fg) }
            }
            HStack {
                Text(fmtTime(live ? player.current : savedAt.map { Int($0) } ?? (file.duration ?? 0)))
                    .font(mono(10)).foregroundStyle(fg.opacity(0.65))
                    .padding(.leading, sent ? 100 : 54)
                Spacer()
                HStack(spacing: 2) {
                    if showTime { Text(messageTime(message.ts)).font(roboto(11)).foregroundStyle(fg.opacity(0.55)) }
                    if sent { Tick(status: message.status) }
                }
                .padding(.trailing, sent ? 7 : 58)
            }
            .offset(y: 4)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(minWidth: 240, maxWidth: 290)
        .task(id: file.local) {
            if let url = file.localURL { bars = await Task.detached { Waveform.bars(for: url) }.value }
        }
    }

    @ViewBuilder private func avatarOrSpeed(live: Bool, fg: Color) -> some View {
        if live {
            Text(player.speed == 1 ? "1×" : player.speed == 1.5 ? "1" + (AppLanguage.locale.decimalSeparator ?? ".") + "5×" : "2×").font(roboto(13, .semibold)).foregroundStyle(fg)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 12).fill(fg.opacity(0.18)))
                .frame(width: 52, height: 52)
                .onTapGesture { player.cycleSpeed() }
        } else {
            ProfileAvatar(id: avatarId, name: avatarName, size: 52)
        }
    }
}

// The colored type icon of a document (Android FileTypeIcon / getFileType).
enum FileKind {
    static func type(name: String, mime: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if mime.hasPrefix("image/") || ["jpg", "jpeg", "png", "gif", "webp", "bmp", "svg"].contains(ext) { return "image" }
        if mime.hasPrefix("video/") || ["mp4", "mov", "webm", "avi", "mkv"].contains(ext) { return "video" }
        if mime.hasPrefix("audio/") || ["mp3", "ogg", "wav", "flac", "aac", "m4a"].contains(ext) { return "audio" }
        switch ext {
        case "pdf": return "pdf"
        case "coura": return "coura"
        case "apk": return "apk"
        case "epub": return "epub"
        case "exe": return "exe"
        case "sql": return "sql"
        case "doc", "docx": return "word"
        case "xls", "xlsx", "csv": return "excel"
        case "ppt", "pptx": return "ppt"
        case "zip", "rar", "tar", "gz", "7z": return "archive"
        case "txt", "md", "log": return "text"
        case "js", "py", "html", "css", "json", "ts", "jsx": return "code"
        default: return "file"
        }
    }
    static func color(_ t: String) -> Color {
        let map: [String: UInt32] = ["word": 0x1e5db3, "pdf": 0xe53935, "coura": 0x2563eb, "apk": 0x3ddc84, "epub": 0x2e7d32, "exe": 0x455a64,
                                     "sql": 0x01579b, "excel": 0x1b7b3a, "ppt": 0xc84b1e, "archive": 0x7b5ea7, "text": 0x1976d2, "code": 0x37474f]
        return Color(hex: map[t] ?? 0x546e7a)
    }
}

struct FileTypeIcon: View {
    let type: String
    var size: CGFloat = 36
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(FileKind.color(type))
            switch type {
            case "word": letter("W", 0.55)
            case "excel": letter("X", 0.55)
            case "ppt": letter("P", 0.55)
            case "pdf": letter("PDF", 0.32)
            case "coura": letter("C", 0.55)
            case "apk": letter("APK", 0.30, Color(hex: 0x0d3d1f))
            case "epub": letter("EPUB", 0.25)
            case "exe": letter("EXE", 0.30)
            case "sql": letter("SQL", 0.30)
            default:
                Image(["archive", "text", "code"].contains(type) ? "file_icon_" + type : "file_icon_file").renderingMode(.template).resizable()
                    .frame(width: size * 0.6, height: size * 0.6).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }
    private func letter(_ s: String, _ k: CGFloat, _ c: Color = .white) -> some View {
        Text(s).font(roboto(size * k, .black)).foregroundStyle(c)
    }
}

// A document (Android DocumentBubbleContent): its icon, name, size and extension, the time; a tap
// downloads it, then opens it.
struct DocumentBubble: View {
    let message: ChatStore.Message
    let file: Attachment
    var onOpen: () -> Void
    @ObservedObject private var downloads = MediaDownloads.shared
    var body: some View {
        let sent = message.sent
        let fg: Color = sent ? .white : Palette.textWhite
        let type = FileKind.type(name: file.name, mime: file.mime)
        let ext = (file.name as NSString).pathExtension.uppercased()
        // My document going out: its upload state in place of the size, the circle on the right
        // (Android UploadingBubble).
        let uploading = sent && (message.status == "sending" || message.status == "error") && file.local != nil
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    FileTypeIcon(type: type)
                    if file.local == nil {
                        Circle().fill(.black.opacity(0.35)).frame(width: 26, height: 26)
                        if downloads.running.contains(message.id) { ProgressView().tint(.white).scaleEffect(0.7) }
                        else if downloads.failed.contains(message.id) { Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white) }
                        else { Image("mi_download").renderingMode(.template).resizable().frame(width: 16, height: 16).foregroundStyle(.white) }
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name.isEmpty ? String(localized: "File", bundle: AppLanguage.bundle) : file.name)
                        .font(roboto(13, .semibold)).foregroundStyle(fg).lineLimit(1)
                    if uploading {
                        HStack(spacing: 6) {
                            UploadStatusText(messageId: message.id, failed: message.status == "error", size: file.size, fg: fg)
                            Spacer(minLength: 0)
                            Text(messageTime(message.ts)).font(roboto(11)).foregroundStyle(fg.opacity(0.45))
                        }
                    } else {
                    // While it downloads: "Starting…", then the percentage (Android).
                    Text(downloads.running.contains(message.id) || downloads.paused.contains(message.id) ? downloads.progressText(message.id)
                         : downloads.failed.contains(message.id) ? String(localized: "Failed — tap to retry", bundle: AppLanguage.bundle)
                         : [file.size > 0 ? formatSize(file.size) : "", ext].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(roboto(11)).foregroundStyle(downloads.failed.contains(message.id) ? Color(hex: 0xff8a80) : fg.opacity(0.6))
                    }
                }
                Spacer(minLength: 8)
                if uploading { UploadCircle(messageId: message.id, failed: message.status == "error", size: 32, onRetry: onOpen) }
                else if message.text.isEmpty { meta(fg) }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            if !message.text.isEmpty {
                Rectangle().fill(sent ? Color.white.opacity(0.12) : Palette.border).frame(height: 1).padding(.horizontal, 10)
                // Same caption as the other files (Android CaptionWithMeta): 16 pt, links, time at 0.6.
                if uploading {
                    Text(linkified(message.text, sent: sent)).font(roboto(16)).foregroundStyle(fg.opacity(0.9)).tint(linkGreen)
                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 8)
                } else {
                    CaptionLine(message: message, fg: fg).padding(.bottom, 2)
                }
            }
        }
        .frame(minWidth: 160, maxWidth: 240)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
    }
    private func meta(_ fg: Color) -> some View {
        HStack(spacing: 2) {
            Text(messageTime(message.ts)).font(roboto(11)).foregroundStyle(fg.opacity(0.45))
            if message.sent { Tick(status: message.status) }
        }
    }
}

// An audio file (not a voice message; Android AudioFileBubbleContent): orange disc with headphones
// and its length, play, the name.
struct AudioFileBubble: View {
    let message: ChatStore.Message
    let file: Attachment
    var onDownload: () -> Void
    @ObservedObject private var player = VoicePlayer.shared
    @ObservedObject private var downloads = MediaDownloads.shared
    var body: some View {
        let fg: Color = message.sent ? .white : Palette.textWhite
        let live = player.playingId == message.id
        // My audio file going out (Android UploadingAudioBubble): play dimmed, its upload state, the circle.
        let uploading = message.sent && (message.status == "sending" || message.status == "error") && file.local != nil
        let failed = message.status == "error"
        let play = { if let u = file.localURL { player.toggle(message.id, url: u, voice: false) } else { onDownload() } }
        HStack(spacing: 10) {
            // The circle plays too; it counts the time while playing, else shows the length (Android).
            VStack(spacing: 1) {
                Image("mi_headphones").renderingMode(.template).resizable().frame(width: 19, height: 19)
                Text(fmtTime(live && player.isPlaying ? player.current : (file.duration ?? 0))).font(roboto(9, .bold))
            }
            .foregroundStyle(.white).frame(width: 52, height: 52).background(Circle().fill(Color(hex: 0xe67e22)))
            .contentShape(Circle())
            .onTapGesture { if !uploading { play() } }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    Button { play() } label: {
                        Image(live && player.isPlaying ? "mi_pause" : "mi_play_arrow").renderingMode(.template).resizable()
                            .frame(width: 34, height: 34).foregroundStyle(uploading ? Color.white.opacity(0.4) : fg)
                    }
                    .disabled(uploading)
                    // A tap or a drag anywhere on the track seeks (Android's scrubber); taller than
                    // the visible 3 pt line so it is easy to hit.
                    GeometryReader { g in
                        let prog = live ? min(max(player.progress, 0), 1) : 0
                        ZStack(alignment: .leading) {
                            Capsule().fill(fg.opacity(0.3)).frame(height: 3)
                            Capsule().fill(fg.opacity(0.9)).frame(width: g.size.width * prog, height: 3)
                            Circle().fill(fg).frame(width: 11, height: 11).offset(x: max(0, g.size.width * prog - 5.5))
                        }
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { v in
                                guard live, file.localURL != nil else { return }
                                player.seek(message.id, fraction: min(max(v.location.x / g.size.width, 0), 1), url: file.localURL, received: !message.sent, voice: false)
                            }
                            .onEnded { v in
                                guard !uploading, file.localURL != nil else { return }
                                player.seek(message.id, fraction: min(max(v.location.x / g.size.width, 0), 1), url: file.localURL, received: !message.sent, voice: false)
                            })
                    }
                    .frame(height: 24)
                }
                // Not here yet: its download's state, else "name · size" (Android PendingAudioBubble).
                if uploading {
                    HStack(spacing: 6) {
                        UploadStatusText(messageId: message.id, failed: failed, size: file.size, fg: fg)
                        Spacer(minLength: 0)
                        Text(messageTime(message.ts)).font(roboto(11)).foregroundStyle(fg.opacity(0.45))
                    }
                    .padding(.leading, 28)
                } else if file.localURL == nil {
                    let failed = downloads.failed.contains(message.id)
                    Text(downloads.running.contains(message.id) || downloads.paused.contains(message.id) ? downloads.progressText(message.id)
                         : failed ? String(localized: "Failed — tap to retry", bundle: AppLanguage.bundle)
                         : [file.name.isEmpty ? "audio" : file.name, file.size > 0 ? formatSize(file.size) : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(roboto(11)).foregroundStyle(failed ? Color(hex: 0xff8a80) : fg.opacity(0.65)).lineLimit(1)
                } else {
                    // "name · size", the time and tick on the same line when there is no caption (Android).
                    HStack(spacing: 2) {
                        Text([file.name.isEmpty ? "audio" : file.name, file.size > 0 ? formatSize(file.size) : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(roboto(11)).foregroundStyle(fg.opacity(0.65)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 6)
                        if message.text.isEmpty {
                            Text(messageTime(message.ts)).font(roboto(11)).foregroundStyle(fg.opacity(0.45))
                            if message.sent { Tick(status: message.status) }
                        }
                    }
                    .padding(.leading, 28)
                }
                if message.text.isEmpty && !uploading && file.localURL == nil {
                    HStack(spacing: 2) {
                        Spacer()
                        Text(messageTime(message.ts)).font(roboto(11)).foregroundStyle(fg.opacity(0.45))
                        if message.sent { Tick(status: message.status) }
                    }
                }
            }
            if uploading { UploadCircle(messageId: message.id, failed: failed, size: 32, onRetry: onDownload) }
            // The download circle while it is not here (Android: its only addition to the audio bubble).
            if file.localURL == nil {
                Button(action: onDownload) {
                    ZStack {
                        Circle().fill(fg.opacity(0.15)).frame(width: 32, height: 32)
                        if downloads.running.contains(message.id) { ProgressView().tint(fg).scaleEffect(0.7) }
                        else if downloads.failed.contains(message.id) { Image(systemName: "arrow.clockwise").font(.system(size: 14, weight: .semibold)).foregroundStyle(fg) }
                        else { Image("mi_download").renderingMode(.template).resizable().frame(width: 18, height: 18).foregroundStyle(fg) }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .frame(minWidth: 220, maxWidth: 270)
        // Its caption under a thin line (Android AudioFileBubbleContent), the time after it.
        if !message.text.isEmpty {
            Rectangle().fill(message.sent ? Color.white.opacity(0.12) : Palette.border).frame(height: 1)
                .padding(.horizontal, 10).frame(maxWidth: 270)
            CaptionLine(message: message, fg: fg).frame(maxWidth: 270, alignment: .leading)
        }
    }
}

// A photo or a video: its picture (a placeholder with its size until downloaded), the time on it;
// a tap opens it full screen.
struct MediaBubble: View {
    let message: ChatStore.Message
    let file: Attachment
    var onOpen: () -> Void
    // A cell of an album: this size, no time over it (the album shows its own).
    var cell: CGSize? = nil
    // With a caption the time goes under the picture, after the caption (Android).
    var showTime = true
    @ObservedObject private var downloads = MediaDownloads.shared
    @State private var thumb: UIImage?

    var body: some View {
        // Its own proportions, 4:3 when unknown (Android imgRatio), at most 260 wide.
        let ratio: CGFloat = {
            if let w = file.width, let h = file.height, w > 0, h > 0 { return CGFloat(h) / CGFloat(w) }
            return 0.75
        }()
        let width: CGFloat = 260
        // My photo or video going out: the picture under a veil with the upload circle (Android
        // UploadingImageBubble / UploadingVideoBubble).
        let uploading = cell == nil && message.sent && (message.status == "sending" || message.status == "error") && file.localURL != nil
        let failed = message.status == "error"
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let thumb {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Rectangle().fill(Palette.surfaceBg2)
                        // Its tiny preview, blurred, until it is here (Android thumbnailBase64).
                        .overlay {
                            if let t = file.thumb.flatMap({ Data(base64Encoded: $0) }).flatMap(UIImage.init(data:)) {
                                Image(uiImage: t).resizable().scaledToFill().blur(radius: 6).clipped()
                                    .overlay(Color.black.opacity(0.2))
                            }
                        }
                        // The circle in the middle: progress while it downloads, else the arrow (retry once failed).
                        .overlay {
                            ZStack {
                                Circle().fill(Color.black.opacity(0.4)).frame(width: 52, height: 52)
                                if downloads.running.contains(message.id) {
                                    let p = Double(downloads.percent[message.id] ?? 0) / 100
                                    if p > 0 {
                                        Circle().trim(from: 0, to: p).stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                            .rotationEffect(.degrees(-90)).frame(width: 44, height: 44)
                                    } else { ProgressView().tint(.white) }
                                } else if downloads.failed.contains(message.id) {
                                    Image(systemName: "arrow.clockwise").font(.system(size: 22, weight: .semibold))
                                } else {
                                    Image("mi_download").renderingMode(.template).resizable().frame(width: 26, height: 26)
                                }
                            }
                            .foregroundStyle(.white)
                        }
                        // Its state or size at the bottom left.
                        .overlay(alignment: .bottomLeading) {
                            Text(downloads.running.contains(message.id) || downloads.paused.contains(message.id) ? downloads.mediaText(message.id)
                                 : downloads.failed.contains(message.id) ? String(localized: "Failed", bundle: AppLanguage.bundle)
                                 : file.kind == "video" && (file.duration ?? 0) > 0 ? formatSize(file.size) + " · " + fmtTime(file.duration ?? 0)
                                 : formatSize(file.size))
                                .font(roboto(12, .semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.4)))
                                .padding(8)
                        }
                }
            }
            .frame(width: cell?.width ?? width, height: cell?.height ?? width * ratio)
            .clipped()
            .overlay { if file.kind == "video" && thumb != nil && !uploading {
                // Smaller in an album's cell (Android 36 dp there).
                let big = cell == nil
                Image("mi_play_arrow").renderingMode(.template).resizable().frame(width: big ? 36 : 28, height: big ? 36 : 28).foregroundStyle(.white)
                    .frame(width: big ? 52 : 36, height: big ? 52 : 36).background(Circle().fill(.black.opacity(big ? 0.45 : 0.38)))
            } }
            // A video here: "length · size" at the bottom left (Android VideoBubbleContent).
            .overlay(alignment: .bottomLeading) { if file.kind == "video" && thumb != nil && !uploading && cell == nil {
                Text([fmtTime(file.duration ?? 0), file.size > 0 ? formatSize(file.size) : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(roboto(12, .semibold)).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .padding(.horizontal, 10).padding(.vertical, 8)
            } }
            .overlay { if uploading {
                ZStack {
                    Color.black.opacity(0.4)
                    UploadCircle(messageId: message.id, failed: failed, size: file.kind == "video" ? 52 : 48,
                                 iconSize: file.kind == "video" ? 26 : 24, onRetry: onOpen)
                }
            } }
            if uploading && file.kind == "video" {
                // Its state at the bottom left, the time at the bottom right (Android).
                UploadVideoLabels(messageId: message.id, failed: failed, size: file.size, time: messageTime(message.ts))
            } else if uploading {
                if showTime {
                    Text(failed ? String(localized: "ctx.upload.failedShort", bundle: AppLanguage.bundle) : messageTime(message.ts))
                        .font(roboto(11)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.5)))
                        .padding(4)
                }
            } else if cell == nil && showTime {
                HStack(spacing: 2) {
                    Text(messageTime(message.ts)).font(roboto(11))
                    if message.sent { Tick(status: message.status) }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.5)))
                .padding(4)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cell == nil ? 10 : 0))
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .task(id: file.local) {
            guard let local = file.local else { return }
            thumb = await BubbleThumbs.get(local, video: file.kind == "video", keep: file.viewOnce != true)
        }
    }
}

// Several photos or videos sent together (Android MediaGridBubble): one, two side by side, one wide
// over two, or four with "+N" on the last; the time of the last over the album, its caption under it.
struct MediaGridBubble: View {
    let msgs: [ChatStore.Message]
    var onOpen: (ChatStore.Message) -> Void
    @ObservedObject private var downloads = MediaDownloads.shared
    // In a channel post: its own time and text show under it.
    var showMeta = true
    // A channel post's grid: the card's whole width (Android wide media).
    var width: CGFloat? = nil
    @AppStorage(BubbleShape.key) private var shapeId = "classic"
    @Environment(\.chatBubbleColor) private var bubbleColor
    private let gap: CGFloat = 2
    var body: some View {
        // The album's caption: the last one written (Android gridCaption); with one, the album and
        // its caption sit in a bubble of their side, as a captioned photo.
        let caption = msgs.last(where: { !$0.text.isEmpty })?.text ?? ""
        let boxed = showMeta && !caption.isEmpty
        let w: CGFloat = width ?? (showMeta ? (boxed ? 242 : 248) : 250)
        let half = (w - gap) / 2
        let first = msgs.first!
        let sent = first.sent
        let fill = sent ? (bubbleColor ?? Palette.bubbleSent) : Palette.bubbleReceived
        let corner = gridCorner(shapeId)
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    switch msgs.count {
                    case 1: cell(0, w, w)
                    case 2: HStack(spacing: gap) { cell(0, half, half * 2); cell(1, half, half * 2) }
                    case 3: VStack(spacing: gap) { cell(0, w, w / 2); HStack(spacing: gap) { cell(1, half, half); cell(2, half, half) } }
                    default:
                        VStack(spacing: gap) {
                            HStack(spacing: gap) { cell(0, half, half); cell(1, half, half) }
                            HStack(spacing: gap) { cell(2, half, half); cell(3, half, half, more: msgs.count > 4 ? msgs.count - 3 : 0) }
                        }
                    }
                }
                // The time of the first, over the pictures in a dark pill when there is no caption.
                if showMeta && !boxed {
                    HStack(spacing: 2) {
                        Text(messageTime(first.ts)).font(roboto(11))
                        if sent { Tick(status: first.status) }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.5)))
                    .padding(6)
                }
            }
            .overlay { downloadAll }
            .overlay { sendStatus }
            .clipShape(RoundedRectangle(cornerRadius: showMeta ? corner : (width != nil ? 0 : 10)))
            // A thin edge of the bubble's colour around the pictures (Android 1.5 dp border).
            .overlay { if showMeta { RoundedRectangle(cornerRadius: corner).stroke(fill, lineWidth: 1.5) } }
            if boxed {
                HStack(alignment: .bottom, spacing: 6) {
                    Text(linkified(caption, sent: sent)).font(roboto(15)).foregroundStyle(sent ? .white : Palette.textWhite).tint(linkGreen)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 2) {
                        Text(messageTime(first.ts)).font(roboto(11)).foregroundStyle(sent ? Color.white.opacity(0.7) : Palette.textMuted)
                        if sent { Tick(status: first.status) }
                    }
                }
                .padding(.horizontal, 5).padding(.vertical, 2).padding(.top, 4)
            }
        }
        // The bubble around it (with its caption) is the message's own (ChatView fileContent).
        .frame(width: w)
    }

    // My album going out (Android GridSendStatus): files sent / total with a ring for the bytes, the
    // cross stopping what has not gone yet; once nothing is sending and some failed, one tap sends
    // them again.
    @ObservedObject private var uploads = UploadProgress.shared
    @ViewBuilder private var sendStatus: some View {
        let mine = msgs.allSatisfy(\.sent)
        let sending = msgs.filter { $0.status == "sending" }
        let failed = msgs.filter { $0.status == "error" }
        if mine && !sending.isEmpty {
            let done = msgs.count - sending.count - failed.count
            let bytes = msgs.reduce(0.0) { acc, m in acc + (m.status == "sending" ? (uploads.value[m.id] ?? 0) : m.status == "error" ? 0 : 1) }
            HStack(spacing: 8) {
                ZStack {
                    Circle().stroke(.white.opacity(0.3), lineWidth: 3)
                    Circle().trim(from: 0, to: bytes / Double(max(msgs.count, 1))).stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
                    Button { for m in sending { uploads.cancel(m.id) } } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white).frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Cancel upload"))
                }
                .frame(width: 28, height: 28)
                Text("\(done)/\(msgs.count)").font(roboto(13, .semibold)).foregroundStyle(.white)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Capsule().fill(Color.black.opacity(0.6)))
        } else if mine && !failed.isEmpty {
            Button { for m in failed { onOpen(m) } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold))
                    Text("Retry upload").font(roboto(13, .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(Color.black.opacity(0.6)))
            }
            .buttonStyle(.plain)
        }
    }

    // Several still to fetch (or one hidden behind "+N"): one button for all, "3 · 12 MB", then the
    // overall percentage (Android DownloadAllButton).
    @ViewBuilder private var downloadAll: some View {
        let pending = msgs.filter { $0.file?.local == nil }
        if pending.count >= 2 || pending.contains(where: { m in (msgs.firstIndex { $0.id == m.id } ?? 0) >= 4 }) {
            let total = pending.reduce(Int64(0)) { $0 + ($1.file?.size ?? 0) }
            let running = pending.filter { downloads.running.contains($0.id) }
            Button { for m in pending where !downloads.running.contains(m.id) { onOpen(m) } } label: {
                HStack(spacing: 8) {
                    if running.isEmpty {
                        Image("mi_download").renderingMode(.template).resizable().frame(width: 20, height: 20)
                        Text("\(pending.count) · " + formatSize(total)).font(roboto(13, .semibold))
                    } else {
                        ProgressView().tint(.white).scaleEffect(0.7)
                        let done = pending.reduce(0.0) { $0 + Double(downloads.percent[$1.id] ?? 0) / 100 * Double($1.file?.size ?? 0) }
                        Text("\(total > 0 ? Int(done * 100 / Double(total)) : 0)%").font(roboto(13, .semibold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(Color.black.opacity(0.6)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Download all"))
        }
    }

    @ViewBuilder private func cell(_ i: Int, _ cw: CGFloat, _ ch: CGFloat, more: Int = 0) -> some View {
        if i < msgs.count, let f = msgs[i].file {
            MediaBubble(message: msgs[i], file: f, onOpen: { onOpen(msgs[i]) }, cell: CGSize(width: cw, height: ch))
                .overlay {
                    if more > 0 {
                        ZStack {
                            Color.black.opacity(0.6)
                            Text("+\(more)").font(roboto(20, .bold)).foregroundStyle(.white)
                        }
                        .allowsHitTesting(false)
                    }
                }
        }
    }
}

// The album a message belongs to, in its order (photos and videos only), or [] when alone.
func albumOf(_ m: ChatStore.Message, in all: [ChatStore.Message]) -> [ChatStore.Message] {
    guard let g = m.file?.gridId else { return [] }
    // Same side only: an album id comes from its sender, who must not slip a file into one of mine.
    let list = all.filter { $0.file?.gridId == g && $0.sent == m.sent }.sorted { ($0.file?.gridIndex ?? 0) < ($1.file?.gridIndex ?? 0) }
    return list.count > 1 ? list : []
}

// Full screen photo or video (black, close at the top).
struct MediaViewer: View {
    let url: URL
    let isVideo: Bool
    let onClose: () -> Void
    @State private var zoom: CGFloat = 1
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if isVideo {
                VideoPlayer(player: AVPlayer(url: url)).ignoresSafeArea()
            } else if let img = UIImage(contentsOfFile: url.path) {
                Image(uiImage: img).resizable().scaledToFit().scaleEffect(zoom)
                    .gesture(MagnificationGesture().onChanged { zoom = max(1, $0) }.onEnded { _ in withAnimation { if zoom < 1.1 { zoom = 1 } } })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button(action: onClose) {
                Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(.white).frame(width: 48, height: 48)
            }
            .padding(8)
            .accessibilityIdentifier("viewerClose")
        }
    }
}

// A file's caption with the time and ticks at its end (Android CaptionWithMeta); its links open.
struct CaptionLine: View {
    let message: ChatStore.Message
    let fg: Color
    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            Text(linkified(message.text, sent: message.sent)).font(roboto(16)).foregroundStyle(fg.opacity(0.9)).tint(linkGreen)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) {
                Text(messageTime(message.ts)).font(roboto(11)).foregroundStyle(fg.opacity(0.6))
                if message.sent { Tick(status: message.status) }
            }
        }
        .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 6)
    }
}

// The sharp thumbnail a photo or video bubble shows (Android bubbleThumbnail: 700 px, JPEG 82),
// made once when first needed and kept sealed next to the file, so a conversation opens on it
// instead of decoding every photo in front of the reader. Never kept for a view-once message.
enum BubbleThumbs {
    nonisolated(unsafe) private static let cache = NSCache<NSString, UIImage>()

    static func forget(_ local: String) { cache.removeObject(forKey: FileTransfer.thumbURL(local).path as NSString) }

    @MainActor static func get(_ local: String, video: Bool, keep: Bool) async -> UIImage? {
        let t = FileTransfer.thumbURL(local)
        if keep, let c = cache.object(forKey: t.path as NSString) { return c }
        if keep, let kept = await Task.detached(operation: { () -> UIImage? in Sealed.read(t).flatMap { UIImage(data: $0) } }).value {
            cache.setObject(kept, forKey: t.path as NSString)
            return kept
        }
        let url = FileTransfer.url(local)
        let made = await Task.detached(operation: { () -> UIImage? in
            guard let img = make(url, video: video) else { return nil }
            if keep, let jpeg = img.jpegData(compressionQuality: 0.82) { try? Sealed.write(jpeg, to: t) }
            return img
        }).value
        if keep, let made { cache.setObject(made, forKey: t.path as NSString) }
        return made
    }

    nonisolated private static func make(_ url: URL, video: Bool) -> UIImage? {
        if video {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 700, height: 700)
            return (try? gen.copyCGImage(at: .zero, actualTime: nil)).map { UIImage(cgImage: $0) }
        }
        // Read at the thumbnail's size straight from the file, its EXIF orientation applied.
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 700]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary).map { UIImage(cgImage: $0) }
    }
}
