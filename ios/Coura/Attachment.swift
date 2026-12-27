import Foundation

// A file of a message (Android MessageEntity's file fields): its kind, name, type and size, where
// it is on the file server with its key, and the local copy once downloaded.
struct Attachment: Codable, Equatable {
    // "image", "video", "audio" (a voice message), "audiofile", "file" (Android message types).
    var kind: String
    var name: String
    var mime: String
    var size: Int64
    var url: String?
    var key: String?              // base64, 32 bytes
    var inline: String?           // the wrapped file itself when no server took it (Android fileData)
    var local: String?            // file name in FileTransfer.mediaDir
    var duration: Int?            // seconds (voice, audio, video)
    var width: Int?
    var height: Int?
    // Opened once by its recipient, then gone ("isViewOnce").
    var viewOnce: Bool? = nil

    var isVoice: Bool { kind == "audio" }

    // From the session-decrypted fields of a received file message.
    static func from(_ o: [String: Any]) -> Attachment {
        let mime = o["fileType"] as? String ?? "application/octet-stream"
        let voice = o["isVoice"] as? Bool == true
        let kind = voice ? "audio" : kindOf(mime: mime)
        let num: (String) -> Int? = { (o[$0] as? NSNumber)?.intValue }
        return Attachment(kind: kind, name: o["fileName"] as? String ?? (voice ? "voice.aac" : "file"), mime: mime,
                          size: (o["fileSize"] as? NSNumber)?.int64Value ?? 0,
                          url: (o["fileUrl"] as? String).flatMap { $0.isEmpty ? nil : $0 }, key: o["fileKey"] as? String,
                          inline: o["fileData"] as? String, local: nil,
                          duration: voice ? num("voiceDur") : (num("audioDurationSec") ?? num("videoDurationSec")),
                          width: num("imageWidth") ?? num("videoWidth"), height: num("imageHeight") ?? num("videoHeight"),
                          viewOnce: o["isViewOnce"] as? Bool == true ? true : nil)
    }

    static func kindOf(mime: String) -> String {
        if mime.hasPrefix("image/") { return "image" }
        if mime.hasPrefix("video/") { return "video" }
        if mime.hasPrefix("audio/") { return "audiofile" }
        return "file"
    }

    // The list preview (Android buildMessagePreview).
    var preview: String {
        // View-once: never the real file name, even in the list (Android buildMessagePreview).
        if let v = viewOnceLabel { return v }
        return kind == "audio" ? String(localized: "Voice message", bundle: AppLanguage.bundle)
            : (name.isEmpty ? String(localized: "File", bundle: AppLanguage.bundle) : name)
    }

    private var viewOnceLabel: String? {
        guard viewOnce == true else { return nil }
        switch kind {
        case "image": return String(localized: "View-once photo", bundle: AppLanguage.bundle)
        case "video": return String(localized: "View-once video", bundle: AppLanguage.bundle)
        case "audio": return String(localized: "View-once voice message", bundle: AppLanguage.bundle)
        case "audiofile": return String(localized: "View-once audio", bundle: AppLanguage.bundle)
        default: return nil
        }
    }

    // What a notification says of it (Android notifTextForFileType): its type, never its name.
    var notifText: String {
        if let v = viewOnceLabel { return v }
        switch kind {
        case "image": return String(localized: "📷 Photo", bundle: AppLanguage.bundle)
        case "video": return String(localized: "🎥 Video", bundle: AppLanguage.bundle)
        case "audio": return String(localized: "🎤 Voice message", bundle: AppLanguage.bundle)
        default: return String(localized: "📄 File", bundle: AppLanguage.bundle)
        }
    }

    // The fields sent inside the session (Android sendFileMessage / sendVoiceFileMessage).
    func fields(caption: String) -> [String: Any] {
        var o: [String: Any] = ["hasFile": true, "fileName": name, "fileSize": size, "fileType": mime]
        if let url { o["fileUrl"] = url }
        if let key { o["fileKey"] = key }
        if let inline { o["fileData"] = inline }
        if isVoice { o["isVoice"] = true; o["voiceDur"] = duration ?? 0 }
        else if kind == "image" { if let width { o["imageWidth"] = width }; if let height { o["imageHeight"] = height } }
        else if kind == "video" { if let width { o["videoWidth"] = width }; if let height { o["videoHeight"] = height }; if let d = duration { o["videoDurationSec"] = d } }
        else if kind == "audiofile", let d = duration { o["audioDurationSec"] = d }
        if !caption.isEmpty { o["caption"] = caption }
        if viewOnce == true { o["isViewOnce"] = true }
        return o
    }

    var localURL: URL? { local.map(FileTransfer.url) }
}

// Human file sizes (Android formatShortFileSize).
func formatSize(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
