import SwiftUI
import CryptoKit

// Link previews (Android LinkPreviewFetcher / LinkPreviewCard): only the sender contacts the site,
// at send time, for its Open Graph title, description and image; the image goes to a file server
// as it is, so the recipient only ever fetches it from there, never from the site.
struct LinkPreview: Codable, Equatable {
    var url: String
    var domain: String
    var title: String?
    var description: String?
    var imageUrl: String?

    // The message fields (Android linkPreviewUrl / Domain / Title / Description / ImageUrl).
    var fields: [String: Any] {
        var o: [String: Any] = ["linkPreviewUrl": url, "linkPreviewDomain": domain]
        if let title { o["linkPreviewTitle"] = title }
        if let description { o["linkPreviewDescription"] = description }
        if let imageUrl { o["linkPreviewImageUrl"] = imageUrl }
        return o
    }

    static func from(_ o: [String: Any]) -> LinkPreview? {
        guard let url = o["linkPreviewUrl"] as? String, !url.isEmpty else { return nil }
        let s: (String) -> String? = { (o[$0] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let p = LinkPreview(url: url, domain: s("linkPreviewDomain") ?? "", title: s("linkPreviewTitle"),
                            description: s("linkPreviewDescription"), imageUrl: s("linkPreviewImageUrl"))
        return p.title == nil && p.imageUrl == nil ? nil : p
    }

    static var enabled: Bool { AccountSpace.current.defaults.object(forKey: "coura.pref.linkPreviews") as? Bool ?? true }

    // The first http(s) address of a text, without the punctuation caught at its end.
    static func firstUrl(_ text: String) -> String? {
        guard let r = text.range(of: #"https?://[^\s<>"']+"#, options: .regularExpression) else { return nil }
        var u = String(text[r])
        while let last = u.last, ".,)]!?;:".contains(last) { u.removeLast() }
        return u
    }

    // The page's Open Graph tags, then its image; nil on any failure (the text goes alone).
    static func fetch(_ url: String, accountSk: Data) async -> (LinkPreview, Data?)? {
        guard enabled, !Net.blocked, let u = URL(string: url), u.scheme == "https" || u.scheme == "http",
              let host = u.host, !isLocal(host) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 6)
        req.setValue("Mozilla/5.0 (compatible; facebookexternalhit/1.1)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await Net.session.data(for: req),
              (resp as? HTTPURLResponse).map({ (200..<400).contains($0.statusCode) }) == true else { return nil }
        let html = String(decoding: data.prefix(512 * 1024), as: UTF8.self)
        let title = meta(html, "og:title") ?? meta(html, "twitter:title") ?? tagTitle(html)
        let desc = meta(html, "og:description") ?? meta(html, "description")
        guard title != nil || desc != nil else { return nil }
        var image: Data? = nil
        if let img = meta(html, "og:image") ?? meta(html, "twitter:image"), let iu = URL(string: img, relativeTo: u)?.absoluteURL,
           iu.scheme == "https", let ih = iu.host, !isLocal(ih),
           let (d, r) = try? await Net.session.data(for: URLRequest(url: iu, timeoutInterval: 6)),
           (r as? HTTPURLResponse)?.statusCode == 200, d.count < 3 * 1024 * 1024, UIImage(data: d) != nil {
            image = d
        }
        let clean: (String?, Int) -> String? = { s, n in s.map { String(decodeEntities($0).trimmingCharacters(in: .whitespacesAndNewlines).prefix(n)) } }
        var p = LinkPreview(url: url, domain: host.hasPrefix("www.") ? String(host.dropFirst(4)) : host,
                            title: clean(title, 200), description: clean(desc, 300), imageUrl: nil)
        if let image { p.imageUrl = await FileTransfer.upload(image, accountSk: accountSk) }
        return (p, image)
    }

    private static func isLocal(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".local")
            || host.range(of: #"^(10\.|127\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|0\.|\[?::1|\[?f[cd])"#, options: .regularExpression) != nil
    }

    private static func meta(_ html: String, _ name: String) -> String? {
        let n = NSRegularExpression.escapedPattern(for: name)
        for p in [#"<meta[^>]+(?:property|name)=["']"# + n + #"["'][^>]*content=["']([^"']*)["']"#,
                  #"<meta[^>]+content=["']([^"']*)["'][^>]*(?:property|name)=["']"# + n + #"["']"#] {
            if let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]),
               let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let r = Range(m.range(at: 1), in: html), !html[r].isEmpty {
                return String(html[r])
            }
        }
        return nil
    }

    private static func tagTitle(_ html: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: #"<title[^>]*>([^<]{1,300})</title>"#, options: [.caseInsensitive]),
              let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        return String(html[r])
    }

    private static func decodeEntities(_ s: String) -> String {
        var out = s
        for (e, c) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " ")] {
            out = out.replacingOccurrences(of: e, with: c)
        }
        return out
    }
}

// The card under a message with a link (Android LinkPreviewCard): its image from the file server,
// the domain, title and description; a tap opens the link.
// A channel or room post's link preview (Android ChannelManager.cleanLinkPreview): kept only for a
// link really in the text, http(s), bounded texts, the domain always recomputed from the address,
// the image only from https (and fetched, as every image, from COURA's file servers).
enum ChannelLinkPreview {
    // Made while the post was typed (ChannelComposePreview), and links whose preview its author closed.
    @MainActor static var composed: [String: LinkPreview] = [:]
    @MainActor static var dismissed: Set<String> = []
    static func read(_ lp: [String: Any]?, text: String) -> LinkPreview? {
        guard let lp, let url = (lp["url"] as? String).map({ String($0.prefix(2000)) }), url.hasPrefix("http://") || url.hasPrefix("https://"),
              !url.contains(" "), text.contains(url), let host = URL(string: url)?.host else { return nil }
        let title = (lp["title"] as? String).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)) }.flatMap { $0.isEmpty ? nil : $0 }
        let desc = (lp["desc"] as? String).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)) }.flatMap { $0.isEmpty ? nil : $0 }
        let img = (lp["img"] as? String).map { String($0.prefix(2000)) }.flatMap { $0.hasPrefix("https://") ? $0 : nil }
        guard title != nil || img != nil else { return nil }
        return LinkPreview(url: url, domain: host, title: title, description: desc, imageUrl: img)
    }

    static func dict(_ p: LinkPreview) -> [String: Any] {
        var o: [String: Any] = ["url": p.url, "domain": p.domain]
        if let t = p.title { o["title"] = t }
        if let d = p.description { o["desc"] = d }
        if let i = p.imageUrl { o["img"] = i }
        return o
    }

    @MainActor static func make(_ text: String, accountSk: Data?) async -> LinkPreview? {
        guard LinkPreview.enabled, let sk = accountSk, let url = LinkPreview.firstUrl(text) else { return nil }
        if dismissed.contains(url) { return nil }
        if let p = composed[url] { return p }
        return await LinkPreview.fetch(url, accountSk: sk)?.0
    }
}

struct LinkPreviewCard: View {
    let preview: LinkPreview
    var sent = false
    @State private var image: UIImage?
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let image {
                Image(uiImage: image).resizable().scaledToFill().frame(maxWidth: .infinity).frame(maxHeight: 160).clipped()
            }
            VStack(alignment: .leading, spacing: 2) {
                if !preview.domain.isEmpty {
                    Text(preview.domain.uppercased()).font(roboto(11, .medium)).lineLimit(1)
                        .foregroundStyle((sent ? Color.white : Palette.textWhite).opacity(0.6))
                }
                if let t = preview.title { Text(t).font(roboto(14, .semibold)).lineLimit(2).foregroundStyle(sent ? .white : Palette.textWhite) }
                if let d = preview.description { Text(d).font(roboto(13)).lineLimit(2).foregroundStyle(sent ? Color.white.opacity(0.75) : Palette.textMuted) }
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture { if let u = URL(string: preview.url) { openURL(u) } }
        .task(id: preview.imageUrl) {
            // Its image only from a known file server (Android isAutoDownloadHost): another one would see
            // who reads the chat and when. The title and text still show.
            guard image == nil, let iu = preview.imageUrl, FileTransfer.isAutoDownloadHost(iu) else { return }
            let cache = FileTransfer.mediaDir.appendingPathComponent("lp_" + SHA256.hash(data: Data(iu.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined())
            // Kept encrypted on the phone (Android LinkPreviewImageCache).
            if let d = Sealed.read(cache), let img = UIImage(data: d) { image = img; return }
            if let d = await FileTransfer.download(iu), let img = UIImage(data: d) {
                image = img
                try? Sealed.write(d, to: cache)
            }
        }
    }
}

// While typing: the preview of the link in the field, or "Loading preview…" (Android).
struct PendingPreviewRow: View {
    let loading: Bool
    let preview: LinkPreview?
    let image: Data?
    let onClose: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            if let image, let img = UIImage(data: image) {
                Image(uiImage: img).resizable().scaledToFill().frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 0) {
                if loading { Text("Loading preview…").font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1) }
                else if let preview {
                    if let t = preview.title { Text(t).font(roboto(13, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(1) }
                    Text(preview.domain).font(roboto(11)).foregroundStyle(Palette.textMuted).lineLimit(1)
                }
            }
            Spacer()
            if loading { ProgressView().scaleEffect(0.7).tint(Palette.accentBlue) }
            else {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.textMuted).frame(width: 28, height: 28)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Palette.bgDark2)
    }
}

// Over a channel's or room's writing bar (Android ChannelLinkPreviewBar): the first link's preview,
// fetched by this phone only while typing; ✕ sends the post without it.
struct ChannelComposePreview: View {
    let text: String
    @State private var url: String?
    @State private var loading = false
    @State private var preview: LinkPreview?
    @State private var image: Data?
    var body: some View {
        Group {
            if let url, !ChannelLinkPreview.dismissed.contains(url), loading || preview != nil {
                PendingPreviewRow(loading: loading, preview: preview, image: image) {
                    ChannelLinkPreview.dismissed.insert(url)
                    preview = nil; image = nil; self.url = nil
                }
            }
        }
        .task(id: LinkPreview.firstUrl(text)) {
            let u = LinkPreview.enabled ? LinkPreview.firstUrl(text) : nil
            guard let u else { url = nil; preview = nil; image = nil; loading = false; return }
            if u == url || ChannelLinkPreview.dismissed.contains(u) { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let sk = AccountSpace.current.privateKey() else { return }
            url = u; preview = nil; image = nil; loading = true
            let r = await LinkPreview.fetch(u, accountSk: sk)
            guard !Task.isCancelled else { return }
            loading = false
            preview = r?.0; image = r?.1
            if let p = r?.0 { ChannelLinkPreview.composed[u] = p }
        }
        .onChange(of: text.isEmpty) { _, empty in
            // Sent (the field emptied): the next post starts afresh.
            if empty { ChannelLinkPreview.composed = [:]; ChannelLinkPreview.dismissed = []; url = nil; preview = nil; image = nil }
        }
    }
}
