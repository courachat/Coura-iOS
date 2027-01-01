import SwiftUI
import UniformTypeIdentifiers
import QuickLook
import Compression

// A whole folder in one .coura, its sub-folders kept (Android FilesFolder). The folder is the one
// the user picks for this encryption only: nothing else of the phone is read, and nothing about the
// folder is kept. Inside, the .coura holds a plain zip (name "<folder>.zip"), as on Android, so a
// folder sealed on one platform opens on the other.

// One file of the picked folder: where it is, its path inside the folder, its size.
struct TreeFile { let url: URL; let path: String; let size: Int }
struct FolderContent { let name: String; let root: URL; let files: [TreeFile]; let emptyDirs: [String]; let folders: Int; let total: Int }

// Reads what the picked folder holds (names and sizes only), sub-folders included.
func readFolder(_ root: URL) -> FolderContent? {
    let fm = FileManager.default
    let base = root.standardizedFileURL.pathComponents
    var files: [TreeFile] = [], dirs: [String] = [], folders = 0
    guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else { return nil }
    for case let url as URL in walk {
        let rel = url.standardizedFileURL.pathComponents.dropFirst(base.count).joined(separator: "/")
        guard !rel.isEmpty else { continue }
        let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        if v?.isDirectory == true {
            folders += 1
            if ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).isEmpty { dirs.append(rel + "/") }
        } else {
            files.append(TreeFile(url: url, path: rel, size: v?.fileSize ?? 0))
        }
    }
    return FolderContent(name: root.lastPathComponent, root: root, files: files, emptyDirs: dirs, folders: folders,
                         total: files.reduce(0) { $0 + $1.size })
}

// A path from inside an archive, made safe to write: no "..", no absolute path, no empty parts.
func safeArchivePath(_ raw: String) -> String? {
    var parts: [String] = []
    for p in raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
        let s = String(p)
        if s.trimmingCharacters(in: .whitespaces).isEmpty || s == "." || s == ".." { continue }
        parts.append(String(s.prefix(120)))
    }
    return parts.isEmpty ? nil : parts.joined(separator: "/")
}

// CRC-32 (zip's), table-driven.
private let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
    var c = UInt32(i)
    for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
    return c
}
private func crc32(_ crc: UInt32, _ data: Data) -> UInt32 {
    var c = ~crc
    data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
        for b in p { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    }
    return ~c
}

private extension Data {
    mutating func le16(_ v: Int) { append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF)) }
    mutating func le32(_ v: UInt32) { for s in [0, 8, 16, 24] { append(UInt8((v >> UInt32(s)) & 0xFF)) } }
    func u16(_ at: Int) -> Int { Int(self[startIndex + at]) | Int(self[startIndex + at + 1]) << 8 }
    func u32(_ at: Int) -> UInt64 { (0..<4).reduce(UInt64(0)) { $0 | UInt64(self[startIndex + at + $1]) << UInt64(8 * $1) } }
    func u64(_ at: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(self[startIndex + at + $1]) << UInt64(8 * $1) } }
}

// The folder as a zip, produced on demand for the encryption (stored entries, each file's CRC read
// first): never the folder in clear on disk, one chunk in memory at a time.
final class ZipStream {
    private struct Entry { let name: String; let url: URL?; let size: UInt32; let crc: UInt32 }
    private var entries: [Entry] = []
    private var index = 0
    private var reader: FileHandle?
    private var offset: UInt32 = 0
    private var central = Data()
    private var pending = Data()
    private var finished = false
    let total: Int
    private(set) var sent = 0

    enum Failure: Error { case tooLarge, unreadable }

    init(_ folder: FolderContent) throws {
        // Plain zip (no zip64): up to 4 GB and 65,000 entries.
        guard folder.total < 4_000_000_000, folder.files.count + folder.emptyDirs.count < 65_000 else { throw Failure.tooLarge }
        for f in folder.files {
            guard let h = try? FileHandle(forReadingFrom: f.url) else { throw Failure.unreadable }
            var crc: UInt32 = 0, size = 0
            while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { crc = crc32(crc, d); size += d.count }
            try? h.close()
            entries.append(Entry(name: folder.name + "/" + f.path, url: f.url, size: UInt32(size), crc: crc))
        }
        for d in folder.emptyDirs { entries.append(Entry(name: folder.name + "/" + d, url: nil, size: 0, crc: 0)) }
        total = folder.total
    }

    func read(_ n: Int) throws -> Data? {
        while pending.count < n && !finished { try fill(n) }
        let out = Data(pending.prefix(n))
        pending = Data(pending.dropFirst(out.count))
        return out
    }

    private func fill(_ n: Int) throws {
        if let r = reader {
            let d = try r.read(upToCount: n) ?? Data()
            if d.isEmpty { try? r.close(); reader = nil; index += 1 } else { pending.append(d); sent += d.count; offset &+= UInt32(d.count) }
            return
        }
        if index < entries.count {
            let e = entries[index]
            let name = Data(e.name.utf8)
            let isDir = e.url == nil
            var local = Data()
            local.le32(0x04034b50); local.le16(20); local.le16(0x0800); local.le16(0)
            local.le16(0); local.le16(0x21)                       // time, date (1980-01-01)
            local.le32(e.crc); local.le32(e.size); local.le32(e.size)
            local.le16(name.count); local.le16(0); local.append(name)
            var c = Data()
            c.le32(0x02014b50); c.le16(20); c.le16(20); c.le16(0x0800); c.le16(0)
            c.le16(0); c.le16(0x21)
            c.le32(e.crc); c.le32(e.size); c.le32(e.size)
            c.le16(name.count); c.le16(0); c.le16(0); c.le16(0); c.le16(0)
            c.le32(isDir ? 0x10 : 0); c.le32(offset); c.append(name)
            central.append(c)
            pending.append(local)
            offset &+= UInt32(local.count)
            if let url = e.url {
                guard let h = try? FileHandle(forReadingFrom: url) else { throw Failure.unreadable }
                reader = h
            } else { index += 1 }
            return
        }
        var end = Data()
        end.le32(0x06054b50); end.le16(0); end.le16(0)
        end.le16(entries.count); end.le16(entries.count)
        end.le32(UInt32(central.count)); end.le32(offset); end.le16(0)
        pending.append(central)
        pending.append(end)
        finished = true
    }
}

// Reading a zip (a decrypted folder): its list from the central directory, one entry written out
// at a time (stored or deflated, zip64 sizes understood).
struct ZipEntryInfo: Identifiable {
    let path: String
    let size: UInt64
    fileprivate let method: Int
    fileprivate let packed: UInt64
    fileprivate let localOffset: UInt64
    var id: String { path }
}

enum ZipReader {
    static func list(_ zip: URL) -> [ZipEntryInfo]? {
        guard let h = try? FileHandle(forReadingFrom: zip), let size = try? h.seekToEnd() else { return nil }
        defer { try? h.close() }
        let tailLen = min(size, 65_557)
        try? h.seek(toOffset: size - tailLen)
        guard let tail = try? h.read(upToCount: Int(tailLen)), tail.count >= 22 else { return nil }
        var eocd = -1
        var i = tail.count - 22
        while i >= 0 { if tail.u32(i) == 0x06054b50 { eocd = i; break }; i -= 1 }
        guard eocd >= 0 else { return nil }
        var count = UInt64(tail.u16(eocd + 10)), cdSize = tail.u32(eocd + 12), cdOffset = tail.u32(eocd + 16)
        // Zip64 end record, through its locator just before.
        if (count == 0xFFFF || cdOffset == 0xFFFF_FFFF), eocd >= 20, tail.u32(eocd - 20) == 0x07064b50 {
            let at = tail.u64(eocd - 20 + 8)
            try? h.seek(toOffset: at)
            if let z = try? h.read(upToCount: 56), z.count == 56, z.u32(0) == 0x06064b50 {
                count = z.u64(32); cdSize = z.u64(40); cdOffset = z.u64(48)
            }
        }
        guard cdSize < 64 << 20 else { return nil }
        try? h.seek(toOffset: cdOffset)
        guard let cd = try? h.read(upToCount: Int(cdSize)) else { return nil }
        var out: [ZipEntryInfo] = []
        var p = 0
        for _ in 0..<count {
            guard p + 46 <= cd.count, cd.u32(p) == 0x02014b50 else { break }
            let method = cd.u16(p + 10)
            var packed = cd.u32(p + 20), plain = cd.u32(p + 24)
            let nameLen = cd.u16(p + 28), extraLen = cd.u16(p + 30), commentLen = cd.u16(p + 32)
            var local = cd.u32(p + 42)
            guard p + 46 + nameLen + extraLen <= cd.count else { break }
            let name = String(decoding: cd.subdata(in: (cd.startIndex + p + 46)..<(cd.startIndex + p + 46 + nameLen)), as: UTF8.self)
            // Zip64 extra field: the 64-bit values, in order, for the fields set to all ones.
            var x = p + 46 + nameLen
            let xEnd = x + extraLen
            while x + 4 <= xEnd {
                let id = cd.u16(x), len = cd.u16(x + 2)
                if id == 0x0001 {
                    var q = x + 4
                    if plain == 0xFFFF_FFFF, q + 8 <= x + 4 + len { plain = cd.u64(q); q += 8 }
                    if packed == 0xFFFF_FFFF, q + 8 <= x + 4 + len { packed = cd.u64(q); q += 8 }
                    if local == 0xFFFF_FFFF, q + 8 <= x + 4 + len { local = cd.u64(q) }
                }
                x += 4 + len
            }
            p += 46 + nameLen + extraLen + commentLen
            if name.hasSuffix("/") { continue }
            guard let safe = safeArchivePath(name) else { continue }
            out.append(ZipEntryInfo(path: safe, size: plain, method: method, packed: packed, localOffset: local))
        }
        return out
    }

    // Writes one entry to `to`.
    static func extract(_ zip: URL, _ e: ZipEntryInfo, to: URL) throws {
        let h = try FileHandle(forReadingFrom: zip)
        defer { try? h.close() }
        try h.seek(toOffset: e.localOffset)
        guard let lh = try h.read(upToCount: 30), lh.count == 30, lh.u32(0) == 0x04034b50 else { throw CocoaError(.fileReadCorruptFile) }
        try h.seek(toOffset: e.localOffset + 30 + UInt64(lh.u16(26)) + UInt64(lh.u16(28)))
        try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: to.path, contents: nil)
        let out = try FileHandle(forWritingTo: to)
        defer { try? out.close() }
        var left = e.packed
        switch e.method {
        case 0:
            while left > 0, let d = try h.read(upToCount: Int(min(left, 1 << 20))), !d.isEmpty { try out.write(contentsOf: d); left -= UInt64(d.count) }
        case 8:
            // Apple's "zlib" here is raw deflate, what zip stores.
            let filter = try OutputFilter(.decompress, using: .zlib) { d in if let d { try out.write(contentsOf: d) } }
            while left > 0, let d = try h.read(upToCount: Int(min(left, 1 << 20))), !d.isEmpty { try filter.write(d); left -= UInt64(d.count) }
            try filter.finalize()
        default:
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}

extension CouraContainer {
    // Checks a .coura just made opens with its key, read to the end (every chunk authenticated),
    // before its original is destroyed. Nothing written.
    static func verify(password: String, input: URL) -> Bool {
        guard let reader = try? FileHandle(forReadingFrom: input) else { return false }
        defer { try? reader.close() }
        guard let header = try? reader.read(upToCount: headerLength), header.count == headerLength, header.prefix(4) == magic,
              let dec = try? couraPasswordFileDecryptorNew(password: password, header: header) else { return false }
        let sealedSize = header.suffix(4).reduce(0) { ($0 << 8) | Int($1) } + 16
        var current = (try? reader.read(upToCount: sealedSize)) ?? Data()
        while !current.isEmpty {
            let next = (try? reader.read(upToCount: sealedSize)) ?? Data()
            guard (try? dec.openChunk(ciphertextWithTag: current, isLast: next.isEmpty)) != nil else { return false }
            current = next
        }
        return true
    }
}

// Destroys a picked file: its whole content written over with random bytes, then deleted. On a
// phone's flash memory no app can promise the old bytes are physically gone (the chip spreads
// writes); the iPhone's own storage encryption covers what may remain.
func destroyFile(_ url: URL) -> Bool {
    if let h = try? FileHandle(forUpdating: url), let size = try? h.seekToEnd() {
        try? h.seek(toOffset: 0)
        var left = size
        while left > 0 {
            let n = Int(min(left, 1 << 20))
            var buf = Data(count: n)
            _ = buf.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
            guard (try? h.write(contentsOf: buf)) != nil else { break }
            left -= UInt64(n)
        }
        try? h.synchronize()
        try? h.close()
    }
    return (try? FileManager.default.removeItem(at: url)) != nil
}

// "Destroy the original" under a sealed result (Android DestroyOriginal): only once the .coura is
// saved, after a confirmation, the .coura checked first. run: 0 done, 1 check failed, 2 not allowed.
struct DestroyOriginal: View {
    let saved: Bool
    let folder: Bool
    let run: () async -> Int
    @State private var confirm = false
    @State private var state = 0   // 0 idle, 1 working, 2 done
    var body: some View {
        VStack(spacing: 6) {
            switch state {
            case 2:
                Text("Original destroyed.").font(roboto(14)).foregroundStyle(Palette.textWhite)
            case 1:
                HStack(spacing: 10) { ProgressView().tint(Palette.appAccent); Text("ctx.files.destroying").font(roboto(14)).foregroundStyle(Palette.textWhite) }
            default:
                Button { confirm = true } label: {
                    Text("Destroy the original").font(roboto(15, .semibold)).foregroundStyle(saved ? Palette.danger : Palette.textMuted)
                        .frame(maxWidth: .infinity).frame(height: 48)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(saved ? Palette.danger.opacity(0.6) : Palette.border, lineWidth: 1))
                }
                .disabled(!saved)
                .accessibilityIdentifier("destroyOriginal")
                if !saved {
                    Text("Save the .coura first to be able to destroy the original.").font(roboto(12)).foregroundStyle(Palette.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.top, 20)
        .alert("Destroy the original?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Destroy", role: .destructive) {
                state = 1
                Task {
                    let r = await run()
                    switch r {
                    case 0: state = 2
                    case 1: state = 0; Toast.shared.show("The .coura does not open correctly: the original was not touched.")
                    default: state = 0; Toast.shared.show("iOS did not allow destroying the whole original.")
                    }
                }
            }
        } message: {
            Text(LocalizedStringKey(folder ? "The original folder and everything in it will be written over, then deleted. Without the key, you will never be able to open them again."
                        : "The original file will be written over, then deleted. Without the key, you will never be able to open it again."))
        }
    }
}

struct EncryptFolderView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var dir = workDir()
    @State private var folder: FolderContent?
    @State private var scoped: URL?
    @State private var reading = false
    @State private var key = ""
    @State private var picking = false
    @State private var progress: Double?
    @State private var result: URL?
    @State private var error = ""
    @State private var exporting = false
    @State private var saved = false

    private var outName: String { (folder?.name ?? "coura") + ".coura" }

    var body: some View {
        VStack(spacing: 0) {
            // Back on the result: to the form, empty, not out of the page.
            FilesPageHeader(title: "Encrypt a folder") { if result != nil { reset() } else { dismiss() } }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let done = result { doneView(done) } else { form }
                }
                .padding(20)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { r in
            guard case .success(let url) = r else { return }
            release()
            guard url.startAccessingSecurityScopedResource() else { error = String(localized: "Couldn't open the file", bundle: AppLanguage.bundle); return }
            scoped = url
            reading = true; error = ""
            Task.detached {
                let content = readFolder(url)
                await MainActor.run {
                    reading = false
                    if content == nil { error = String(localized: "Couldn't open the file", bundle: AppLanguage.bundle) }
                    else if content!.files.isEmpty { error = String(localized: "This folder is empty.", bundle: AppLanguage.bundle) }
                    else { folder = content }
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: result.map { FileDoc(url: $0) }, contentType: .data,
                      defaultFilename: outName) { r in
            switch r {
            case .success: saved = true; Toast.shared.show(".coura file saved.")
            // Cancelled by the user: nothing failed.
            case .failure(let e): if (e as? CocoaError)?.code != .userCancelled { Toast.shared.show("Upload failed") }
            }
        }
        .onDisappear { release(); try? FileManager.default.removeItem(at: dir) }
    }

    private func release() { scoped?.stopAccessingSecurityScopedResource(); scoped = nil }

    @ViewBuilder private var form: some View {
        FilesSectionTitle(text: "Folder")
        if reading {
            HStack(spacing: 12) {
                ProgressView().tint(Palette.appAccent)
                Text("Reading the folder…").font(roboto(14)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(16).background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg))
        } else if let f = folder {
            HStack(spacing: 12) {
                Image("mi_folder").renderingMode(.template).resizable().frame(width: 28, height: 28).foregroundStyle(Palette.appAccent)
                    .frame(width: 52, height: 52).background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg2))
                VStack(alignment: .leading, spacing: 0) {
                    Text(f.name).font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(2)
                    Text("\(f.files.count) files · \(f.folders) sub-folders · \(sizeText(f.total))").font(roboto(12)).foregroundStyle(Palette.textMuted)
                }
                Spacer()
                if progress == nil {
                    Button { picking = true } label: { Text("Change").font(roboto(14, .medium)).foregroundStyle(Palette.appAccent) }
                }
            }
            .padding(12).background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg))
        } else {
            PickButton(label: "Choose a folder") { picking = true }
        }
        FilesSectionTitle(text: "Key")
        KeyBar(key: $key, enabled: progress == nil)
        if !key.isEmpty { StrengthMeter(key: key) }
        if !error.isEmpty { Text(error).font(roboto(13)).foregroundStyle(Palette.danger).padding(.top, 10) }
        Spacer().frame(height: 24)
        if let p = progress {
            Text("Encrypting…").font(roboto(14)).foregroundStyle(Palette.textWhite).padding(.bottom, 8)
            if p < 0 { ProgressView().tint(Palette.appAccent).frame(maxWidth: .infinity) }
            else { ProgressView(value: p).tint(Palette.appAccent) }
        } else {
            PrimaryButton(title: "Encrypt", enabled: folder != nil && !key.isEmpty && !reading, action: encrypt)
                .accessibilityIdentifier("encrypt")
        }
        Text("The access to this folder is used for this encryption only and not kept.")
            .font(roboto(12)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.top, 14)
    }

    @ViewBuilder private func doneView(_ done: URL) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 52)).foregroundStyle(Color(hex: 0x16A34A))
            Text("Folder encrypted").font(roboto(18, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 6)
            Text(outName).font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        ResultButtons(done: done, outName: outName, onSave: { exporting = true })
        FilesSectionTitle(text: "Your key")
        KeyBar(key: $key, enabled: false)
        Text("Keep your key safe: without it, nobody can open this file, not even you.")
            .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.top, 10)
        // Each file written over then deleted, then the folder itself.
        if let picked = folder {
            DestroyOriginal(saved: saved, folder: true) {
                let k = key
                return await Task.detached { () -> Int in
                    guard CouraContainer.verify(password: k, input: done) else { return 1 }
                    var failed = 0
                    for f in picked.files where !destroyFile(f.url) { failed += 1 }
                    let rootGone = (try? FileManager.default.removeItem(at: picked.root)) != nil
                    return failed == 0 && rootGone ? 0 : 2
                }.value
            }
        }
    }

    private func encrypt() {
        guard let f = folder else { return }
        error = ""
        progress = -1
        let k = key, out = dir.appendingPathComponent(UUID().uuidString + ".coura")
        Task.detached {
            var ok = false
            if let zip = try? ZipStream(f) {
                Task { @MainActor in progress = 0 }
                ok = (try? CouraContainer.encrypt(password: k, source: { try zip.read($0) }, total: zip.total,
                                                  name: f.name + ".zip", mime: "application/zip", output: out) { p in
                    Task { @MainActor in progress = min(1, p) }
                }) != nil
            }
            await MainActor.run {
                progress = nil
                if ok { result = out } else { try? FileManager.default.removeItem(at: out); error = String(localized: "Encryption error.", bundle: AppLanguage.bundle) }
            }
        }
    }

    private func reset() {
        if let r = result { try? FileManager.default.removeItem(at: r) }
        result = nil; folder = nil; key = ""; saved = false
        release()
    }
}

// A decrypted folder: its files, each to open, or everything saved with its sub-folders.
struct ArchiveView: View {
    let zip: URL
    let name: String
    let onClose: () -> Void
    @State private var entries: [ZipEntryInfo]?
    @State private var preview: URL?
    @State private var saving = false
    @State private var exportDir: URL?
    @State private var exporting = false
    @State private var work = workDir()

    var body: some View {
        VStack(spacing: 0) {
            FilesPageHeader(title: name.hasSuffix(".zip") ? String(name.dropLast(4)) : name, onBack: onClose)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let list = entries {
                        Text("\(list.count) files · \(sizeText(Int(list.reduce(UInt64(0)) { $0 + $1.size })))")
                            .font(roboto(13)).foregroundStyle(Palette.textMuted)
                        Button { saveAll(list) } label: {
                            HStack(spacing: 6) {
                                if saving { ProgressView().tint(.white) } else {
                                    Image("coura_save").renderingMode(.template).resizable().frame(width: 18, height: 18)
                                    Text("Save all").font(roboto(15, .semibold))
                                }
                            }
                            .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 50)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent))
                        }
                        .disabled(saving || list.isEmpty)
                        .padding(.top, 12)
                        VStack(spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.id) { i, e in
                                Button { open(e) } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text((e.path as NSString).lastPathComponent).font(roboto(14)).foregroundStyle(Palette.textWhite).lineLimit(1)
                                            let d = (e.path as NSString).deletingLastPathComponent
                                            if !d.isEmpty { Text(d).font(roboto(11)).foregroundStyle(Palette.textMuted).lineLimit(1) }
                                        }
                                        Spacer()
                                        Text(sizeText(Int(e.size))).font(roboto(12)).foregroundStyle(Palette.textMuted)
                                    }
                                    .padding(.horizontal, 14).padding(.vertical, 11).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if i < list.count - 1 { Rectangle().fill(Palette.border).frame(height: 1) }
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg))
                        .padding(.top, 14)
                    } else {
                        ProgressView().tint(Palette.appAccent).frame(maxWidth: .infinity).padding(30)
                    }
                }
                .padding(20)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .fullScreenCover(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            if let preview { DecryptedFileViewer(url: preview, onClose: { self.preview = nil }) }
        }
        .fileExporter(isPresented: $exporting, document: exportDir.map { FolderDoc(url: $0) }, contentType: .folder,
                      defaultFilename: exportDir?.lastPathComponent) { r in
            if case .success = r { Toast.shared.show("Folder saved.") }
        }
        .task {
            let z = zip
            let list = await Task.detached { ZipReader.list(z) ?? [] }.value
            entries = list
        }
        .onDisappear { try? FileManager.default.removeItem(at: work) }
    }

    // One file of the archive, to the system viewer.
    private func open(_ e: ZipEntryInfo) {
        let z = zip, to = work.appendingPathComponent("open-" + UUID().uuidString).appendingPathComponent((e.path as NSString).lastPathComponent)
        Task.detached {
            let ok = (try? ZipReader.extract(z, e, to: to)) != nil
            await MainActor.run { if ok { preview = to } else { Toast.shared.show("Couldn't open the file") } }
        }
    }

    // Everything, sub-folders kept, handed to the system "save to Files" sheet as one folder.
    private func saveAll(_ list: [ZipEntryInfo]) {
        saving = true
        let z = zip, root = work.appendingPathComponent("all-" + UUID().uuidString)
            .appendingPathComponent(name.hasSuffix(".zip") ? String(name.dropLast(4)) : name)
        Task.detached {
            var ok = true
            for e in list {
                // Entries are "<folder>/…": the folder itself is the exported one.
                var rel = e.path
                if let slash = rel.firstIndex(of: "/"), rel[..<slash] == root.lastPathComponent { rel = String(rel[rel.index(after: slash)...]) }
                if (try? ZipReader.extract(z, e, to: root.appendingPathComponent(rel))) == nil { ok = false; break }
            }
            await MainActor.run {
                saving = false
                if ok { exportDir = root; exporting = true } else { Toast.shared.show("Upload failed") }
            }
        }
    }
}

// A folder handed to the system "save to Files" sheet.
struct FolderDoc: FileDocument {
    static var readableContentTypes: [UTType] { [.folder] }
    let url: URL
    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { try FileWrapper(url: url) }
}

// Under a sealed result (Android ResultButtons): Save across, then Forward (into a conversation,
// the key to send another way) and Share.
struct ResultButtons: View {
    let done: URL
    let outName: String
    let onSave: () -> Void
    @State private var forwarding = false
    var body: some View {
        VStack(spacing: 10) {
            Button(action: onSave) {
                HStack(spacing: 8) {
                    Image("coura_save").renderingMode(.template).resizable().frame(width: 18, height: 18)
                    Text("Save").font(roboto(15, .semibold))
                }
                .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 50)
                .background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent))
            }
            HStack(spacing: 12) {
                Button {
                    Toast.shared.show("Send the key another way than the file.")
                    forwarding = true
                } label: {
                    HStack(spacing: 6) {
                        Image("ic_forward").renderingMode(.template).resizable().frame(width: 18, height: 18)
                        Text("Forward").font(roboto(15, .semibold)).lineLimit(1)
                    }
                    .foregroundStyle(Palette.appAccent).frame(maxWidth: .infinity).frame(height: 50)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
                }
                .accessibilityIdentifier("forwardCoura")
                // Under its own name (the work copy has a random one), the key reminder as it leaves.
                ShareLink(item: FileViewer.namedCopy(done, name: outName)) {
                    HStack(spacing: 6) {
                        Image("ic_share").renderingMode(.template).resizable().frame(width: 16, height: 16)
                        Text("Share").font(roboto(15, .semibold)).lineLimit(1)
                    }
                    .foregroundStyle(Palette.appAccent).frame(maxWidth: .infinity).frame(height: 50)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
                }
                .simultaneousGesture(TapGesture().onEnded { Toast.shared.show("Send the key another way than the file.") })
            }
        }
        .padding(.top, 20)
        .fullScreenCover(isPresented: $forwarding) {
            let size = (try? FileManager.default.attributesOfItem(atPath: done.path)[.size] as? Int) ?? 0
            ForwardView(items: [ForwardItem(text: "", file: Attachment(kind: "file", name: outName, mime: "application/octet-stream",
                                                                     size: Int64(size), url: nil, key: nil, inline: nil, local: nil,
                                                                     duration: nil, width: nil, height: nil),
                                            fileURL: done)],
                        onDismiss: { forwarding = false })
        }
    }
}
