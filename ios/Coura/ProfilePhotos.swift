import SwiftUI

// Profile and group photos, as Android's ProfilePhotoManager: the photo is kept on the phone, and
// uploaded encrypted once (CFV1, wrapped as JSON) to a file server; only a small descriptor
// {"url","k","iv"} travels, inside the Signal session for a contact ("PROFILE_PHOTO:<descriptor>"
// or "PROFILE_PHOTO:DELETE") and as a group system notice for a group ("GRP_PHOTO:…"). Who gets
// mine follows Privacy → Profile photo; "Hide profile photos" hides everyone else's.
@MainActor
final class ProfilePhotos: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: ProfilePhotos { AccountSpace.current.object(ProfilePhotos.self) { ProfilePhotos() } }
    let space = AccountSpace.current
    static let myKey = "__my_photo__"
    // The one-time-link tab's own photo: local only, never uploaded or sent to contacts.
    static let myLinkKey = "__my_link_photo__"
    private static let myDescriptorKey = "coura.photo.myDescriptor"
    private static let pendingKey = "coura.photo.pendingSync"
    private static func groupDescriptorKey(_ gid: String) -> String { "coura.photo.groupDescriptor." + gid }
    private static func lastTsKey(_ id: String) -> String { "coura.photo.lastTs." + id }
    private static let profilePrefix = "PROFILE_PHOTO:", groupPrefix = "GRP_PHOTO:"

    // Bumped on every change: avatars redraw.
    @Published private(set) var version = 0
    private var cache: [String: UIImage] = [:]
    private var missing = Set<String>()
    private let d = AccountSpace.current.defaults

    private var dir: URL {
        let dir = space.dir.appendingPathComponent("photos")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func file(_ id: String) -> URL {
        dir.appendingPathComponent(id.replacingOccurrences(of: "/", with: "_") + ".jpg")
    }

    var photosHidden: Bool { d.bool(forKey: PrivacyPrefs.photosHiddenKey) }

    // The photo shown for an ID, a group or one of mine; others' are hidden while "Hide" is on
    // (mine still shows in my own profile).
    func image(_ id: String) -> UIImage? {
        if id != Self.myKey && id != Self.myLinkKey && photosHidden { return nil }
        if let img = cache[id] { return img }
        if missing.contains(id) { return nil }
        guard let data = try? Data(contentsOf: file(id)), let img = UIImage(data: data) else { missing.insert(id); return nil }
        cache[id] = img
        return img
    }

    private func save(_ id: String, _ jpeg: Data?) {
        if let jpeg, let img = UIImage(data: jpeg) {
            try? jpeg.write(to: file(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            cache[id] = img
            missing.remove(id)
        } else {
            try? FileManager.default.removeItem(at: file(id))
            cache[id] = nil
            missing.insert(id)
        }
        version += 1
    }

    // A photo kept as it is (a link contact's, or the one I sent to it).
    func setStored(_ id: String, jpeg: Data?) { save(id, jpeg) }

    // Centered square, at most 1024 px, JPEG 85 % (Android compressForUpload).
    static func compress(_ image: UIImage, maxSide: CGFloat = 1024, quality: CGFloat = 0.85) -> Data? {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        let side = min(w, h)
        let out = min(side, maxSide)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let drawn = UIGraphicsImageRenderer(size: CGSize(width: out, height: out), format: format).image { _ in
            let k = out / side
            image.draw(in: CGRect(x: -(w - side) / 2 * k, y: -(h - side) / 2 * k, width: w * k, height: h * k))
        }
        return drawn.jpegData(compressionQuality: quality)
    }

    // Everything sends need from the account.
    struct Sender {
        let id: String, pub: String, sk: Data, store: FileKeyValueStore
        @MainActor init?(_ account: Account) {
            guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return nil }
            self.id = id; self.pub = pub; self.sk = sk; self.store = account.store
        }
    }

    // Encrypted once and uploaded; the descriptor, or nil when no server took it.
    private func upload(_ jpeg: Data, sk: Data) async -> String? {
        guard let sealed = try? FileTransfer.seal(jpeg),
              let url = await FileTransfer.upload(sealed.body, accountSk: sk, contentType: "application/json") else { return nil }
        return jsonString(["url": url, "k": sealed.key.base64EncodedString(), "iv": ""])
    }

    private func descriptorUrl(_ json: String?) -> String? {
        guard let json, let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
        return obj["url"] as? String
    }

    private func download(_ json: String) async -> Data? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let url = obj["url"] as? String, let k = (obj["k"] as? String).flatMap({ Data(base64Encoded: $0) }),
              FileTransfer.isAutoDownloadHost(url), let body = await FileTransfer.download(url) else { return nil }
        return try? FileTransfer.open(body, key: k)
    }

    // MARK: My photo

    func setMine(_ image: UIImage, account: Account, chats: ChatStore) {
        guard let hd = Self.compress(image), let s = Sender(account) else { return }
        let old = d.string(forKey: Self.myDescriptorKey)
        save(Self.myKey, hd)
        Task {
            if let descriptor = await upload(hd, sk: s.sk) {
                d.set(descriptor, forKey: Self.myDescriptorKey)
                if let oldUrl = descriptorUrl(old) { await FileTransfer.delete(oldUrl, accountSk: s.sk) }
            }
            await broadcast(sending: true, s, chats: chats)
        }
    }

    func deleteMine(account: Account, chats: ChatStore) {
        guard let s = Sender(account) else { return }
        let old = d.string(forKey: Self.myDescriptorKey)
        save(Self.myKey, nil)
        d.removeObject(forKey: Self.myDescriptorKey)
        Task {
            await broadcast(sending: false, s, chats: chats)
            if let oldUrl = descriptorUrl(old) { await FileTransfer.delete(oldUrl, accountSk: s.sk) }
        }
    }

    func setLinkPhoto(_ image: UIImage) { save(Self.myLinkKey, Self.compress(image, maxSide: 640, quality: 0.6)) }
    func deleteLinkPhoto() { save(Self.myLinkKey, nil) }

    // The stored descriptor, or one made now from the local photo.
    private func ensureDescriptor(_ s: Sender) async -> String? {
        if let stored = d.string(forKey: Self.myDescriptorKey), !stored.isEmpty { return stored }
        guard let jpeg = try? Data(contentsOf: file(Self.myKey)), let descriptor = await upload(jpeg, sk: s.sk) else { return nil }
        d.set(descriptor, forKey: Self.myDescriptorKey)
        return descriptor
    }

    // The stored copy goes from the server: whoever kept its link and key gets nothing any more.
    private func dropStored(_ s: Sender) async {
        guard let url = descriptorUrl(d.string(forKey: Self.myDescriptorKey)) else { return }
        d.removeObject(forKey: Self.myDescriptorKey)
        await FileTransfer.delete(url, accountSk: s.sk)
    }

    private func isContact(_ id: String, chats: ChatStore) -> Bool {
        chats.conversation(id).map { $0.name != $0.id } ?? false
    }

    private func notice(_ content: String, to toId: String, _ s: Sender) async -> Bool {
        guard let encrypted = try? await Messenger.signalEncrypt(content, to: toId, myId: s.id, store: s.store, relays: RelayPool()) else { return false }
        let payload: [String: Any] = [
            "type": "message", "from": s.id, "to": toId, "encrypted": encrypted, "nokey": true, "ttl": 604800,
            "id": UUID().uuidString.lowercased(), "ts": Int64(Date().timeIntervalSince1970 * 1000),
        ]
        return (try? await Messenger.sendPayload(payload, to: toId, myPubkeyHex: s.pub, privkey: s.sk, relays: RelayPool())) != nil
    }

    // My photo (or its removal) to those the privacy setting allows; a removal goes to everyone.
    private func broadcast(sending: Bool, _ s: Sender, chats: ChatStore) async {
        let privacy = PrivacyPrefs.photoPrivacy
        if privacy == "nobody" && sending { return }
        let peers = chats.conversations.map(\.id).filter { !$0.isEmpty && $0 != s.id && !LinkEngine.isLink($0) }
        let contacts = peers.filter { isContact($0, chats: chats) }
        let everyone = peers.filter { isContact($0, chats: chats) || chats.conversation($0)?.inList == true }
        let recipients = !sending || privacy == "everyone" ? everyone : contacts
        if recipients.isEmpty { return }
        let content: String
        if sending {
            guard let descriptor = await ensureDescriptor(s) else { d.set(true, forKey: Self.pendingKey); return }
            content = Self.profilePrefix + descriptor
        } else {
            content = Self.profilePrefix + "DELETE"
        }
        var failed = false
        for to in recipients {
            if !(await notice(content, to: to, s)) { failed = true }
        }
        d.set(failed, forKey: Self.pendingKey)
    }

    // Retried when the last broadcast could not reach everyone.
    func retryPending(account: Account, chats: ChatStore, groups: GroupStore) async {
        guard d.bool(forKey: Self.pendingKey), let s = Sender(account) else { return }
        let has = PrivacyPrefs.photoPrivacy != "nobody" && FileManager.default.fileExists(atPath: file(Self.myKey).path)
        await broadcast(sending: has, s, chats: chats)
        for g in groups.groups where g.adminId == s.id && d.bool(forKey: Self.groupDescriptorKey(g.id) + "-pending") {
            await broadcastGroup(g.id, sending: FileManager.default.fileExists(atPath: file(g.id).path), s, members: g.members)
        }
    }

    // Sent along with each message to a contact (Android sendProfilePhotoTo).
    func sendTo(_ toId: String, account: Account, chats: ChatStore) {
        guard !toId.isEmpty, !LinkEngine.isLink(toId), !photosHidden, let s = Sender(account), toId != s.id else { return }
        let privacy = PrivacyPrefs.photoPrivacy
        let allowed = privacy == "everyone" || (privacy == "contacts" && isContact(toId, chats: chats))
        Task {
            let content: String
            if allowed {
                guard let descriptor = await ensureDescriptor(s) else { return }
                content = Self.profilePrefix + descriptor
            } else {
                content = Self.profilePrefix + "DELETE"
            }
            if !(await notice(content, to: toId, s)) { d.set(true, forKey: Self.pendingKey) }
        }
    }

    // Privacy → Profile photo changed (Android setPrivacy).
    func privacyChanged(from prev: String, to new: String, account: Account, chats: ChatStore) {
        guard prev != new, let s = Sender(account) else { return }
        let hasPhoto = FileManager.default.fileExists(atPath: file(Self.myKey).path)
        Task {
            if new == "nobody" {
                await broadcast(sending: false, s, chats: chats)
                await dropStored(s)
            } else if new == "contacts" {
                let others = chats.conversations.map(\.id).filter { !$0.isEmpty && $0 != s.id && !LinkEngine.isLink($0) && !isContact($0, chats: chats) }
                var failed = false
                for to in others {
                    if !(await notice(Self.profilePrefix + "DELETE", to: to, s)) { failed = true }
                }
                if failed { d.set(true, forKey: Self.pendingKey) }
                if prev == "everyone" { await dropStored(s) }
                if hasPhoto { await broadcast(sending: true, s, chats: chats) }
            } else if hasPhoto {
                await broadcast(sending: true, s, chats: chats)
            }
        }
    }

    // "Hide profile photos": mine is withdrawn from everyone (kept here), shown again when it ends.
    func hiddenChanged(_ hidden: Bool, account: Account, chats: ChatStore) {
        version += 1
        guard let s = Sender(account) else { return }
        let hasPhoto = FileManager.default.fileExists(atPath: file(Self.myKey).path)
        Task {
            if hidden { await broadcast(sending: false, s, chats: chats) }
            else if hasPhoto { await broadcast(sending: true, s, chats: chats) }
        }
    }

    // A contact's photo (or its removal), never older than the last one applied.
    func received(from: String, text: String, ts: Int64) async {
        let key = Self.lastTsKey(from.uppercased())
        if ts < (d.object(forKey: key) as? NSNumber)?.int64Value ?? 0 { return }
        let value = String(text.dropFirst(Self.profilePrefix.count))
        if value == "DELETE" || value.isEmpty {
            save(from, nil); d.set(NSNumber(value: ts), forKey: key); return
        }
        guard let jpeg = await download(value) else { return }
        save(from, jpeg)
        d.set(NSNumber(value: ts), forKey: key)
    }

    // MARK: Group photos (administrators)

    func setGroup(_ gid: String, image: UIImage, account: Account, members: [String]) {
        guard let hd = Self.compress(image), let s = Sender(account) else { return }
        let old = d.string(forKey: Self.groupDescriptorKey(gid))
        save(gid, hd)
        Task {
            if let descriptor = await upload(hd, sk: s.sk) {
                d.set(descriptor, forKey: Self.groupDescriptorKey(gid))
                if let oldUrl = descriptorUrl(old) { await FileTransfer.delete(oldUrl, accountSk: s.sk) }
            }
            await broadcastGroup(gid, sending: true, s, members: members)
        }
    }

    func deleteGroup(_ gid: String, account: Account, members: [String]) {
        guard let s = Sender(account) else { return }
        let old = d.string(forKey: Self.groupDescriptorKey(gid))
        save(gid, nil)
        d.removeObject(forKey: Self.groupDescriptorKey(gid))
        Task {
            await broadcastGroup(gid, sending: false, s, members: members)
            if let oldUrl = descriptorUrl(old) { await FileTransfer.delete(oldUrl, accountSk: s.sk) }
        }
    }

    private func broadcastGroup(_ gid: String, sending: Bool, _ s: Sender, members: [String]) async {
        let pendingKey = Self.groupDescriptorKey(gid) + "-pending"
        var content = Self.groupPrefix + "DELETE"
        if sending {
            var descriptor = d.string(forKey: Self.groupDescriptorKey(gid))
            if descriptor?.isEmpty ?? true, let jpeg = try? Data(contentsOf: file(gid)) {
                descriptor = await upload(jpeg, sk: s.sk)
                if let descriptor { d.set(descriptor, forKey: Self.groupDescriptorKey(gid)) }
            }
            guard let descriptor, !descriptor.isEmpty else { d.set(true, forKey: pendingKey); return }
            content = Self.groupPrefix + descriptor
        }
        var failed = false
        for member in members where member != s.id {
            let payload: [String: Any] = [
                "type": "group_message", "from": s.id, "to": member, "groupId": gid, "encrypted": content,
                "grpSystem": true, "grpEvent": "group_photo", "nokey": true,
                "id": UUID().uuidString.lowercased(), "ts": Int64(Date().timeIntervalSince1970 * 1000),
            ]
            if (try? await Messenger.sendPayload(payload, to: member, myPubkeyHex: s.pub, privkey: s.sk, relays: RelayPool())) == nil { failed = true }
        }
        d.set(failed, forKey: pendingKey)
    }

    func receivedGroup(_ gid: String, text: String, ts: Int64) async {
        let key = Self.lastTsKey("grp-" + gid)
        if ts < (d.object(forKey: key) as? NSNumber)?.int64Value ?? 0 { return }
        let value = String(text.dropFirst(Self.groupPrefix.count))
        if value == "DELETE" || value.isEmpty {
            save(gid, nil); d.set(NSNumber(value: ts), forKey: key); return
        }
        guard let jpeg = await download(value) else { return }
        save(gid, jpeg)
        d.set(NSNumber(value: ts), forKey: key)
    }

    // Wipe: every photo and descriptor goes.
    func reset() {
        try? FileManager.default.removeItem(at: dir)
        cache = [:]; missing = []
        for k in d.dictionaryRepresentation().keys where k.hasPrefix("coura.photo.") { d.removeObject(forKey: k) }
        version += 1
    }
}

// Fullscreen photo (Android ProfilePhotoFullscreen): back, title, and for my own photo the
// pencil (change) and the bin (delete).
struct ProfilePhotoFullscreen: View {
    let image: UIImage
    var title: LocalizedStringKey = "Profile photo"
    var editable = false
    let onDismiss: () -> Void
    var onEdit: () -> Void = {}
    var onDelete: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button(action: onDismiss) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(.white).frame(width: 36, height: 36)
                }
                Text(title).font(roboto(16)).foregroundStyle(.white)
                Spacer()
                if editable {
                    Button(action: onEdit) {
                        Image(systemName: "pencil").font(.system(size: 20)).foregroundStyle(.white).frame(width: 36, height: 36)
                    }
                    Button(action: onDelete) {
                        Image("ic_delete_trash").renderingMode(.template).resizable().frame(width: 22, height: 22)
                            .foregroundStyle(.white).frame(width: 36, height: 36)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color.black.opacity(0.7))
            Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black.ignoresSafeArea())
    }
}

// Photo crop (Android ProfilePhotoCropScreen): the whole photo under a square frame, darkened
// outside it; pinch to zoom, drag to move, the photo always covering the frame; rotate turns the
// photo itself. Cancel / rotate / Done; what the frame shows is what is saved, at 640×640.
struct ProfilePhotoCropView: View {
    let source: UIImage
    let onCancel: () -> Void
    let onDone: (UIImage) -> Void
    @State private var image: UIImage?
    @State private var scale: CGFloat = 0
    @State private var pos: CGPoint = .zero
    @State private var gestureStart: (scale: CGFloat, pos: CGPoint)?
    private let margin: CGFloat = 20

    private var img: UIImage { image ?? source }
    private var pixelSize: CGSize { CGSize(width: img.size.width * img.scale, height: img.size.height * img.scale) }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let area = geo.size
                let side = max(0, min(area.width, area.height) - 2 * margin)
                let frame = CGRect(x: (area.width - side) / 2, y: (area.height - side) / 2, width: side, height: side)
                ZStack(alignment: .topLeading) {
                    Color.black
                    if scale > 0 {
                        Image(uiImage: img).resizable()
                            .frame(width: pixelSize.width * scale, height: pixelSize.height * scale)
                            .offset(x: pos.x, y: pos.y)
                    }
                    Path { p in
                        p.addRect(CGRect(origin: .zero, size: area))
                        p.addRect(frame)
                    }
                    .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
                    Path { p in
                        for i in 1...2 {
                            let x = frame.minX + side * CGFloat(i) / 3, y = frame.minY + side * CGFloat(i) / 3
                            p.move(to: CGPoint(x: x, y: frame.minY)); p.addLine(to: CGPoint(x: x, y: frame.maxY))
                            p.move(to: CGPoint(x: frame.minX, y: y)); p.addLine(to: CGPoint(x: frame.maxX, y: y))
                        }
                    }
                    .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
                    Rectangle().stroke(Color.white, lineWidth: 1).frame(width: side, height: side).offset(x: frame.minX, y: frame.minY)
                }
                .clipped()
                .contentShape(Rectangle())
                .gesture(SimultaneousGesture(MagnificationGesture(), DragGesture(minimumDistance: 0))
                    .onChanged { v in
                        guard side > 0, scale > 0 else { return }
                        let start = gestureStart ?? (scale, pos)
                        if gestureStart == nil { gestureStart = start }
                        let minS = minScale(side)
                        let newScale = min(max(start.scale * (v.first ?? 1), minS), minS * 8)
                        let k = newScale / start.scale
                        let c = v.second?.startLocation ?? CGPoint(x: frame.midX, y: frame.midY)
                        let t = v.second?.translation ?? .zero
                        let moved = CGPoint(x: c.x - (c.x - start.pos.x) * k + t.width, y: c.y - (c.y - start.pos.y) * k + t.height)
                        scale = newScale
                        pos = clamp(newScale, moved, frame)
                    }
                    .onEnded { _ in gestureStart = nil })
                .onAppear { place(frame) }
                .onChange(of: area) { _, _ in scale = 0; place(frame) }
                .onChange(of: image) { _, _ in scale = 0; place(frame) }
                .background(Color.clear.preference(key: CropFrameKey.self, value: frame))
            }
            .onPreferenceChange(CropFrameKey.self) { cropFrame = $0 }
            bottomBar(frame: cropFrame)
        }
        .background(Color.black.ignoresSafeArea())
    }

    @State private var cropFrame: CGRect = .zero

    private func bottomBar(frame: CGRect) -> some View {
        HStack {
            Text("Cancel").font(roboto(16)).foregroundStyle(Color(hex: 0x4caf50)).padding(8)
                .onTapGesture(perform: onCancel)
            Spacer()
            Button { image = rotated(img) } label: {
                Image(systemName: "rotate.right").font(.system(size: 22)).foregroundStyle(.white)
            }
            Spacer()
            Text("Done").font(roboto(16, .semibold)).foregroundStyle(Color(hex: 0x4caf50)).padding(8)
                .onTapGesture { finish(frame) }
        }
        .padding(.horizontal, 32).padding(.vertical, 16)
        .background(Color(hex: 0x111111))
    }

    private func minScale(_ side: CGFloat) -> CGFloat {
        side <= 0 ? 1 : max(side / pixelSize.width, side / pixelSize.height)
    }

    private func clamp(_ sc: CGFloat, _ p: CGPoint, _ frame: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, frame.maxX - pixelSize.width * sc), frame.minX),
                y: min(max(p.y, frame.maxY - pixelSize.height * sc), frame.minY))
    }

    private func place(_ frame: CGRect) {
        guard frame.width > 0 else { return }
        let sc = minScale(frame.width)
        scale = sc
        pos = CGPoint(x: frame.minX + (frame.width - pixelSize.width * sc) / 2, y: frame.minY + (frame.height - pixelSize.height * sc) / 2)
    }

    private func rotated(_ image: UIImage) -> UIImage {
        let size = CGSize(width: image.size.height, height: image.size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            ctx.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
            ctx.cgContext.rotate(by: .pi / 2)
            image.draw(in: CGRect(x: -image.size.width / 2, y: -image.size.height / 2, width: image.size.width, height: image.size.height))
        }
    }

    private func finish(_ frame: CGRect) {
        guard frame.width > 0, scale > 0 else { return }
        let left = (frame.minX - pos.x) / scale, top = (frame.minY - pos.y) / scale, len = frame.width / scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let out = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 640), format: format).image { _ in
            let k = 640 / len
            img.draw(in: CGRect(x: -left * k, y: -top * k, width: pixelSize.width * k, height: pixelSize.height * k))
        }
        onDone(out)
    }
}

private struct CropFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}
