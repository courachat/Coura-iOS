import Foundation
import UIKit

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
    // Several photos or videos sent together (Android media grid): the album, its place, its size.
    var gridId: String? = nil
    var gridIndex: Int? = nil
    var gridTotal: Int? = nil
    // A tiny preview (48 px JPEG, base64) shown blurred until the photo or video is downloaded
    // (Android imageThumbEnc / videoThumbEnc); never for a view-once one.
    var thumb: String? = nil
    // A view-once file of a channel or room post, opened here (or, on my own, by a participant).
    var opened: Bool? = nil

    var isVoice: Bool { kind == "audio" }

    // From the session-decrypted fields of a received file message.
    // group: a group's message, whose album keys are mediaGroup* ("groupId" names the group there);
    // one-to-one, groupId/groupTotal/groupIndex (Android's wire names).
    static func from(_ o: [String: Any], group: Bool = false) -> Attachment {
        var a = fromFields(o)
        let id = o[group ? "mediaGroupId" : "groupId"] as? String
        if let id, !id.isEmpty, a.kind == "image" || a.kind == "video" {
            a.gridId = id
            a.gridTotal = (o[group ? "mediaGroupTotal" : "groupTotal"] as? NSNumber)?.intValue ?? 1
            a.gridIndex = (o[group ? "mediaGroupIndex" : "groupIndex"] as? NSNumber)?.intValue ?? 0
        }
        return a
    }

    private static func fromFields(_ o: [String: Any]) -> Attachment {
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
                          viewOnce: o["isViewOnce"] as? Bool == true ? true : nil,
                          thumb: (kind == "image" || kind == "video") && o["isViewOnce"] as? Bool != true
                            ? Thumb.open((o[kind == "image" ? "imageThumbEnc" : "videoThumbEnc"] as? String) ?? "") : nil)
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
        else if let thumb, let jpeg = Data(base64Encoded: thumb), let enc = Thumb.embed(jpeg) {
            if kind == "image" { o["imageThumbEnc"] = enc } else if kind == "video" { o["videoThumbEnc"] = enc }
        }
        if let gridId { o["groupId"] = gridId; o["groupTotal"] = gridTotal ?? 1; o["groupIndex"] = gridIndex ?? 0 }
        return o
    }

    var localURL: URL? { local.map(FileTransfer.url) }
}

// The tiny previews of photos and videos, in Android's format: a small CFV1 envelope with its key
// inside ({"e2e","sig","encryptedKey":{"k","v":"CFV1","plain"},"data"}), carried inside the
// encrypted message (FileTransferManager.encryptFileE2E / decryptFileE2E).
enum Thumb {
    static func embed(_ jpeg: Data) -> String? {
        guard let sealed = try? FileTransfer.seal(jpeg),
              let o = try? JSONSerialization.jsonObject(with: sealed.body) as? [String: Any], let data = o["data"] as? String else { return nil }
        let key = jsonString(["k": sealed.key.base64EncodedString(), "v": "CFV1", "plain": true])
        return jsonString(["e2e": true, "sig": true, "encryptedKey": key, "data": data])
    }

    static func open(_ envelope: String) -> String? {
        guard !envelope.isEmpty, envelope.count < 64_000,
              let o = try? JSONSerialization.jsonObject(with: Data(envelope.utf8)) as? [String: Any],
              let ek = o["encryptedKey"] as? String,
              let k = (try? JSONSerialization.jsonObject(with: Data(ek.utf8)) as? [String: Any])?["k"] as? String,
              let key = Data(base64Encoded: k), let data = o["data"] as? String,
              let jpeg = try? FileTransfer.open(Data(jsonString(["data": data]).utf8), key: key), jpeg.count < 32_000 else { return nil }
        return jpeg.base64EncodedString()
    }

    // 48 px wide, JPEG quality 40 (Android tinyPreviewJpeg).
    static func tiny(_ image: UIImage) -> String? {
        let w: CGFloat = 48
        let h = max(1, (w * image.size.height / max(1, image.size.width)).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return small.jpegData(compressionQuality: 0.4)?.base64EncodedString()
    }
}

// Human file sizes (Android formatShortFileSize).
// A file's size as Android formatFileSizeCoura: 1024-based, one decimal ("1.2 MB" / "1,2 Mo"), empty for 0.
func formatSize(_ bytes: Int64) -> String {
    guard bytes > 0 else { return "" }
    let b = AppLanguage.bundle, l = AppLanguage.locale
    if bytes < 1024 { return String(format: String(localized: "%@ B", bundle: b), String(bytes)) }
    if bytes < 1_048_576 { return String(format: String(localized: "%@ KB", bundle: b), String(format: "%.1f", locale: l, Double(bytes) / 1024)) }
    return String(format: String(localized: "%@ MB", bundle: b), String(format: "%.1f", locale: l, Double(bytes) / 1_048_576))
}
