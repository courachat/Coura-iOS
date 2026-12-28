import SwiftUI

// Who can see and reach me (Android coura-*-privacy keys): "everyone", "contacts" or "nobody".
// Read from anywhere (the inbox, the directory entry), hence plain UserDefaults.
enum PrivacyPrefs {
    static let photoKey = "coura.privacy.photo", photosHiddenKey = "coura.privacy.photosHidden"
    static let groupKey = "coura.privacy.group", idKey = "coura.privacy.id", callKey = "coura.privacy.call"
    // Defaults as on Android: photo, groups and calls "My contacts"; messages "Everyone" (the
    // cold-start behavior, unchanged unless the user opts into a stricter setting).
    static var photoPrivacy: String { AccountSpace.current.defaults.string(forKey: photoKey) ?? "contacts" }
    static var groupPrivacy: String { AccountSpace.current.defaults.string(forKey: groupKey) ?? "contacts" }
    static var idPrivacy: String { AccountSpace.current.defaults.string(forKey: idKey) ?? "everyone" }
    static var callPrivacy: String { AccountSpace.current.defaults.string(forKey: callKey) ?? "contacts" }
    static var allKeys: [String] { [photoKey, photosHiddenKey, groupKey, idKey, callKey] }

    static func label(_ value: String) -> String {
        switch value { case "everyone": return "Everyone"; case "nobody": return "Nobody"; default: return "My contacts" }
    }
    static let options = ["everyone", "contacts", "nobody"]
}

// Android's radio: a blue disc with a white dot when chosen, a grey ring otherwise.
struct PrivacyRadio: View {
    let selected: Bool
    var body: some View {
        ZStack {
            if selected {
                Circle().fill(Palette.accentBlue)
                Circle().fill(.white).frame(width: 10, height: 10)
            } else {
                Circle().stroke(Color(hex: 0x8b949e), lineWidth: 2)
            }
        }
        .frame(width: 22, height: 22)
    }
}

// The header of these sub-pages: back arrow and an 18 pt bold title on the secondary background,
// a faint line under it in light theme.
struct SubPageHeader: View {
    let title: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text(LocalizedStringKey(title)).font(roboto(18, .bold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 8).padding(.vertical, 12)
            .background(Palette.bgDark2)
            if scheme != .dark { Rectangle().fill(Palette.border.opacity(0.3)).frame(height: 1) }
        }
    }
}

// Groups / Messages / Calls (Android GroupPrivacySheet, IdLookupPrivacySheet, CallPrivacySheet):
// the question, the three choices; a tap saves and goes back.
struct PrivacyChoiceView: View {
    enum Kind { case groups, messages, calls }
    let kind: Kind
    var onChanged: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss

    private var key: String { kind == .groups ? PrivacyPrefs.groupKey : kind == .messages ? PrivacyPrefs.idKey : PrivacyPrefs.callKey }
    private var current: String { kind == .groups ? PrivacyPrefs.groupPrivacy : kind == .messages ? PrivacyPrefs.idPrivacy : PrivacyPrefs.callPrivacy }

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader(title: kind == .groups ? "Groups" : kind == .messages ? "Messages" : "Calls")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(LocalizedStringKey(kind == .groups ? "Who can add me to a group" : kind == .messages ? "Who can write to me" : "Who can call me"))
                        .font(roboto(20, .bold)).foregroundStyle(Palette.textWhite)
                        .padding(.bottom, kind == .messages ? 12 : 24)
                    ForEach(PrivacyPrefs.options, id: \.self) { option in
                        HStack(spacing: 16) {
                            PrivacyRadio(selected: current == option)
                            Text(LocalizedStringKey(PrivacyPrefs.label(option))).font(roboto(17)).foregroundStyle(Palette.textWhite)
                            Spacer()
                        }
                        .padding(.vertical, 14).contentShape(Rectangle())
                        .onTapGesture {
                            AccountSpace.current.defaults.set(option, forKey: key)
                            onChanged(option)
                            dismiss()
                        }
                        .accessibilityIdentifier("privacy-" + option)
                    }
                    if kind == .messages {
                        Text("With “My contacts”, only people you saved in your contacts can start a conversation with you. With “Nobody”, nobody can start one. Either way, your phone refuses other messages, even if the sender has your ID or your QR code, and conversations already started carry on normally.")
                            .font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.6)).lineSpacing(3)
                            .padding(.top, 12)
                        HStack(alignment: .top, spacing: 10) {
                            Image("mi_lightbulb").renderingMode(.template).resizable().frame(width: 20, height: 20)
                                .foregroundStyle(Color(hex: 0xF59E0B))
                            Text("With “My contacts” or “Nobody”, your ID is also removed from the public directory: someone who types it gets “not found”, and your ID no longer leads to your key.\n\nTo talk with someone while keeping this setting, share a one-time link with them (Profile → One-time link). It opens a private conversation without ever sending your ID.")
                                .font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.7)).lineSpacing(3)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
                        .padding(.top, 20)
                    }
                }
                .padding(24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

// Profile photo (Android ProfilePhotoPrivacySheet): who sees it, then "Hide profile photos". A
// choice stays on the page; while photos are hidden no choice shows as checked.
struct PhotoPrivacyView: View {
    @AppStorage(PrivacyPrefs.photoKey) private var selected = "contacts"
    @AppStorage(PrivacyPrefs.photosHiddenKey) private var hidden = false
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader(title: "Profile photo")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Who can see my profile photo").font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.bottom, 24)
                    ForEach(PrivacyPrefs.options, id: \.self) { option in
                        HStack(spacing: 16) {
                            PrivacyRadio(selected: selected == option && !hidden)
                            Text(LocalizedStringKey(PrivacyPrefs.label(option))).font(roboto(17)).foregroundStyle(Palette.textWhite)
                            Spacer()
                        }
                        .padding(.vertical, 14).contentShape(Rectangle())
                        .onTapGesture {
                            let prev = selected
                            selected = option
                            if hidden { hidden = false; ProfilePhotos.shared.hiddenChanged(false, account: account, chats: chats) }
                            ProfilePhotos.shared.privacyChanged(from: prev, to: option, account: account, chats: chats)
                        }
                        .accessibilityIdentifier("privacy-" + option)
                    }
                    Rectangle().fill(Palette.border).frame(height: 1).padding(.vertical, 8)
                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Hide profile photos").font(roboto(15)).foregroundStyle(Palette.textWhite)
                            Text("Hide all photos (yours and other people's)").font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.65))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        CouraSwitch(isOn: Binding(get: { hidden }, set: { v in
                            hidden = v
                            ProfilePhotos.shared.hiddenChanged(v, account: account, chats: chats)
                            Toast.shared.show(v ? "✓ Profile photos hidden" : "✓ Profile photos shown again")
                        }))
                    }
                    .padding(.vertical, 8)
                }
                .padding(24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}
