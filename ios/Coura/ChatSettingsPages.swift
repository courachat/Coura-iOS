import SwiftUI

// Settings → Chats sub-pages, as Android's ChatSettingsScreen: disappearing messages, quality of
// photos and videos sent, automatic download, storage.
enum ChatPrefs {
    // Android TTL_NEVER: "off".
    static let ttlNever: Int64 = 3_153_600_000
    static let ttlKey = "coura.pref.messageTtl", qualityKey = "coura.pref.mediaQuality"
    static let ttlOptions: [(Int64, String)] = [
        (ttlNever, "ctx.ttl.off"), (300, "5 min"), (1800, "30 min"), (3600, "1 hour"), (21600, "6 hours"), (43200, "12 hours"),
        (86400, "24 hours"), (604800, "7 days"), (1_296_000, "15 days"), (2_592_000, "30 days"),
    ]
    // The delay messages leave with, nil when off (Android defaultConversationTtl).
    static var defaultTtl: Int64? {
        let v = AccountSpace.current.defaults.object(forKey: ttlKey) as? Int64 ?? ttlNever
        return v >= 1 && v < ttlNever ? v : nil
    }
    static func ttlLabel(_ v: Int64) -> String { ttlOptions.first { $0.0 == v }?.1 ?? "ctx.ttl.off" }
    static let qualityOptions: [(String, String, String)] = [
        ("standard", "Standard", "Fast sending, light photos and videos"),
        ("high", "High quality", "Sharper, slower sending, more data"),
        ("original", "Original", "Untouched, much slower sending, much more data"),
    ]
}

struct DisappearingMessagesView: View {
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var account: Account
    @AppStorage(ChatPrefs.ttlKey) private var ttl: Int = Int(ChatPrefs.ttlNever)
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Disappearing messages")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Set how long before messages disappear from conversations").font(roboto(13))
                        .foregroundStyle(Palette.textWhite.opacity(0.65)).lineSpacing(3).padding(.top, 16)
                    Text("Chats without a custom delay follow this setting, for you and the person you're talking to.").font(roboto(13))
                        .foregroundStyle(Palette.textWhite.opacity(0.65)).lineSpacing(3).padding(.top, 8).padding(.bottom, 16)
                    ForEach(ChatPrefs.ttlOptions, id: \.0) { value, label in
                        HStack(spacing: 16) {
                            PrivacyRadio(selected: Int64(ttl) == value)
                            Text(LocalizedStringKey(label)).font(roboto(17)).foregroundStyle(Palette.textWhite)
                            Spacer()
                        }
                        .padding(.vertical, 14).contentShape(Rectangle())
                        .onTapGesture { ttl = Int(value); ConversationTtl.shareDefaultChange(chats: chats, account: account); dismiss() }
                        .accessibilityIdentifier("ttl-\(value)")
                    }
                }
                .padding(.horizontal, 24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct MediaQualityView: View {
    @AppStorage(ChatPrefs.qualityKey) private var quality = "standard"
    @Pref("stripMetadata") private var stripMetadata = true
    var body: some View {
        // Metadata kept (Privacy): always the original, the others greyed.
        let locked = !stripMetadata
        let shown = locked ? "original" : quality
        let path = String(localized: "Settings", bundle: AppLanguage.bundle) + " → " + String(localized: "Privacy", bundle: AppLanguage.bundle)
        VStack(spacing: 0) {
            PageHeader(title: "Quality of photos and videos sent")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(ChatPrefs.qualityOptions, id: \.0) { value, label, body in
                        HStack(spacing: 16) {
                            ZStack {
                                if shown == value {
                                    Circle().fill(locked ? Palette.textMuted : Palette.accentBlue)
                                    Circle().fill(.white).frame(width: 10, height: 10)
                                } else {
                                    Circle().stroke(Color(hex: 0x8b949e), lineWidth: 2)
                                }
                            }
                            .frame(width: 22, height: 22)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(LocalizedStringKey(label)).font(roboto(17)).foregroundStyle(Palette.textWhite)
                                Text(LocalizedStringKey(body)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 12).contentShape(Rectangle())
                        .opacity(locked && shown != value ? 0.4 : 1)
                        .onTapGesture { if !locked { quality = value } }
                    }
                    Text(locked ? "Since metadata is kept (\(path)), photos and videos are sent in original quality."
                                : "Location, device and capture date are removed by default (\(path)).")
                        .font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3).padding(.top, 12)
                }
                .padding(.horizontal, 24).padding(.top, 8)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct AutoDownloadView: View {
    @Pref("autoDlPhotos") private var photos = true
    @Pref("autoDlVideos") private var videos = false
    @Pref("autoDlDocs") private var docs = false
    @Pref("autoDlMobile") private var mobile = true
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Automatic download")
            ScrollView {
                VStack(spacing: 0) {
                    Text("Received media that download by themselves. The rest waits for a tap. Voice messages and view-once messages always download, so they open right away.")
                        .font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 32).padding(.top, 18).padding(.bottom, 12)
                    InfoCard {
                        ToggleRow(title: "Photos", note: photos ? "Always downloads automatically" : "Downloads when you tap it", isOn: $photos)
                        ToggleRow(title: "Videos", note: videos ? "Always downloads automatically" : "Downloads when you tap it", isOn: $videos)
                        ToggleRow(title: "Documents and audio files", note: docs ? "Always downloads automatically" : "Downloads when you tap it", isOn: $docs)
                    }
                    Spacer().frame(height: 14)
                    InfoCard {
                        // Shown as "Wi-Fi only": the inverse of the stored "mobile" flag.
                        WifiOnlyRow(isOn: Binding(get: { !mobile }, set: { mobile = !$0 }))
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    static var summary: String {
        let d = AccountSpace.current.defaults
        let on: (String, Bool) -> Bool = { k, def in d.object(forKey: "coura.pref." + k) as? Bool ?? def }
        let parts = [("Photos", on("autoDlPhotos", true)), ("Videos", on("autoDlVideos", false)), ("Documents and audio files", on("autoDlDocs", false))]
            .filter(\.1).map { String(localized: String.LocalizationValue($0.0), bundle: AppLanguage.bundle) }
        return parts.isEmpty ? String(localized: "ctx.autodl.none", bundle: AppLanguage.bundle) : parts.joined(separator: " · ")
    }
}

private struct WifiOnlyRow: View {
    @Binding var isOn: Bool
    var body: some View {
        HStack(spacing: 12) {
            Text("Automatic download over Wi-Fi only").font(roboto(17)).foregroundStyle(Palette.textWhite)
                .frame(maxWidth: .infinity, alignment: .leading)
            CouraSwitch(isOn: $isOn)
        }
        .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
    }
}

// Storage: the space media take, and the temporary files that can go at any time.
struct StorageView: View {
    @State private var media: Int64?
    @State private var temp: Int64?
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Storage")
            ScrollView {
                VStack(spacing: 14) {
                    InfoCard {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Media in your conversations").font(roboto(17)).foregroundStyle(Palette.textWhite)
                                Text("Removed with their message, or when it disappears.").font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(media.map(StorageView.format) ?? "…").font(roboto(15)).foregroundStyle(Palette.settingsSubText)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 14)
                    }
                    InfoCard {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Temporary files").font(roboto(17)).foregroundStyle(Palette.textWhite)
                                Text("Previews and copies made while viewing or sharing. Clearing them deletes no message or media.")
                                    .font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3)
                                Text(temp.map(StorageView.format) ?? "…").font(roboto(15)).foregroundStyle(Palette.settingsSubText).padding(.top, 3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                StorageView.clearTemp()
                                refresh()
                                Toast.shared.show("Temporary files cleared")
                            } label: {
                                Text("ctx.storage.clear").font(roboto(15, .medium)).foregroundStyle((temp ?? 0) > 0 ? Palette.accentBlue : Palette.textMuted)
                                    .padding(.horizontal, 12).frame(height: 40)
                            }
                            .disabled((temp ?? 0) == 0)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 14)
                    }
                }
                .padding(.top, 16).padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear(perform: refresh)
    }

    private func refresh() {
        media = StorageView.size(StorageView.mediaDir)
        temp = StorageView.size(FileManager.default.temporaryDirectory)
    }

    static var mediaDir: URL {
        AccountSpace.current.dir.appendingPathComponent("media")
    }

    static func size(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        return total
    }

    static func clearTemp() {
        let dir = FileManager.default.temporaryDirectory
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: f)
        }
    }

    static func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
