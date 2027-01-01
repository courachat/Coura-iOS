import SwiftUI

// "Notifications", as Android's NotificationsScreen: messages, calls, then display and delivery.
struct NotificationsView: View {
    @Pref("notifMessages") private var messages = true
    @Pref("conversationSounds") private var conversationSounds = false
    @Pref("notifCalls") private var calls = true
    @Pref("callVibrate") private var vibrate = true
    @Pref("callFullScreen") private var fullScreen = true
    @AppStorage("coura.pref.ringtone") private var ringtone = "default"
    @State private var showRingtone = false
    @AppStorage("coura.pref.notifContent") private var content = "full"
    @State private var showContent = false

    private func contentLabel(_ id: String) -> String {
        switch id { case "name_only": return "Name only"; case "none": return "Neither name nor content"; default: return "Name and content" }
    }

    var body: some View {
        SettingsPage(title: "Notifications") {
            InfoSectionTitle(text: "Messages")
            InfoCard {
                ToggleRow(title: "Notification", note: "Get a notification for new messages", isOn: $messages)
                // The system notification settings of COURA (Android opens the channel settings).
                NavRow(title: "Customize", note: "Change sound and vibration settings") { openNotificationSettings() }
                ToggleRow(title: "Conversation sounds", note: "Play a sound when opening a conversation", isOn: $conversationSounds)
            }
            InfoSectionTitle(text: "Calls")
            InfoCard {
                ToggleRow(title: "Notifications", note: "Get a notification for incoming calls", isOn: $calls)
                NavRow(title: "Ringtone", note: ringtone == "none" ? "None" : "Default") { showRingtone = true }
                ToggleRow(title: "Vibrate", note: "Vibrate the device for an incoming call", isOn: $vibrate)
                ToggleRow(title: "Full screen calls",
                          note: "A call turns the screen on and shows full screen. When off, it arrives as a simple notification.",
                          isOn: $fullScreen)
            }
            InfoSectionTitle(text: "Display and delivery")
            InfoCard {
                ChoiceRow(title: "Notification content", note: "What is shown in notifications.", value: contentLabel(content)) {
                    showContent = true
                }
                // iOS wakes the app now and then (Background App Refresh): Android's periodic mode.
                NavRow(title: "Background reception", value: "Periodic check")
                NavRow(title: "Notifications on the lock screen", note: "Choose whether COURA content shows when the phone is locked") {
                    openNotificationSettings()
                }
            }
        }
        .overlay {
            if showContent {
                RadioDialog(title: "Notification content",
                            options: [("full", "Name and content"), ("name_only", "Name only"), ("none", "Neither name nor content")],
                            initial: content, onCancel: { showContent = false }, onConfirm: { key in
                    content = key
                    showContent = false
                }, instant: true)
            }
            if showRingtone {
                RadioDialog(title: "Ringtone", options: [("default", "Default"), ("none", "None")],
                            initial: ringtone, onCancel: { showRingtone = false }, onConfirm: { key in
                    ringtone = key
                    showRingtone = false
                }, instant: true)
            }
        }
    }
}

@MainActor
func openNotificationSettings() {
    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
}

// "Privacy", as Android's PrivacyScreen: who can see and reach me, app protection, conversations,
// and remote destruction.
struct PrivacyView: View {
    @Pref("incognitoKeyboard") private var incognito = true
    @State private var disguise = Disguise.shared.kind != nil
    @Pref("hideCallIp") private var hideIp = false
    // The same switch as the conversation menu (Android coura-keymode).
    @ObservedObject private var keyModeState = KeyMode.shared
    @Pref("linkApproval") private var linkApproval = false
    @Pref("stripMetadata") private var stripMetadata = true
    @AppStorage(PrivacyPrefs.photoKey) private var photo = "contacts"
    @AppStorage(PrivacyPrefs.photosHiddenKey) private var photosHidden = false
    @AppStorage(PrivacyPrefs.groupKey) private var group = "contacts"
    @AppStorage(PrivacyPrefs.idKey) private var idPrivacy = "everyone"
    @AppStorage(PrivacyPrefs.callKey) private var call = "contacts"
    @EnvironmentObject var account: Account
    @State private var sub: Sub?
    @State private var showChatLockCode = false
    @State private var chooseDisguise = false
    @ObservedObject private var appLock = AppLock.shared
    @AppStorage(VoiceDisguise.key) private var voiceMode = VoiceDisguise.off
    private var voiceLabel: String {
        switch voiceMode { case VoiceDisguise.low: return "Low voice"; case VoiceDisguise.high: return "High voice"
                           case VoiceDisguise.whisper: return "Whispered voice"; default: return "Off" }
    }

    enum Sub: Hashable, Identifiable {
        case photo, groups, messages, calls, blocked, appLock, remoteWipe, voice
        var id: Self { self }
    }

    var body: some View {
        SettingsPage(title: "Privacy") {
            InfoSectionTitle(text: "Who can see and reach me")
            InfoCard {
                NavRow(title: "Profile photo", value: photosHidden ? "Hidden" : PrivacyPrefs.label(photo)) { sub = .photo }
                    .accessibilityIdentifier("privacy-photo")
                NavRow(title: "Groups", value: PrivacyPrefs.label(group)) { sub = .groups }
                    .accessibilityIdentifier("privacy-groups")
                NavRow(title: "Messages", value: PrivacyPrefs.label(idPrivacy)) { sub = .messages }
                    .accessibilityIdentifier("privacy-messages")
                NavRow(title: "Calls", value: PrivacyPrefs.label(call)) { sub = .calls }
                    .accessibilityIdentifier("privacy-calls")
            }
            InfoSectionTitle(text: "App protection")
            InfoCard {
                NavRow(title: "App lock", value: appLock.enabled ? "On" : "Off") { sub = .appLock }
                    .accessibilityIdentifier("privacy-applock")
                ToggleRow(title: "Incognito keyboard",
                          note: "Ask your keyboard not to remember what you type in Coura (works with most keyboards)",
                          isOn: $incognito)
                ToggleRow(title: "Disguise mode",
                          note: "When this mode is on, COURA shows up as a harmless app on your device, hiding its identity from prying eyes.",
                          isOn: Binding(get: { disguise }, set: { on in
                              if on { chooseDisguise = true } else { Disguise.shared.disable(); disguise = false }
                          }))
                    .accessibilityIdentifier("privacy-disguise")
            }
            InfoSectionTitle(text: "Conversations")
            InfoCard {
                ToggleRow(title: "Hide my IP address during calls",
                          note: "Your calls go through a relay server: the other person does not see your IP address. Quality may be slightly lower. Always on with a one-time link.",
                          isOn: $hideIp)
                ToggleRow(title: "Key mode",
                          note: "Add an extra layer of encryption to your conversations with a secret key that you share only with your recipient",
                          isOn: $keyModeState.enabled)
                ToggleRow(title: "Ask for my approval for link connections",
                          note: "When someone uses your QR code or invitation link, you see the name they give and accept or decline before the conversation opens",
                          isOn: $linkApproval)
                ToggleRow(title: "Remove metadata from photos and videos",
                          note: "Location, date, phone model and other hidden information are removed before sending. Turn off only to send an original, for example as evidence.",
                          isOn: $stripMetadata)
                NavRow(title: "Disguise my voice", value: voiceLabel) { sub = .voice }
                    .accessibilityIdentifier("privacy-voice")
                NavRow(title: "Blocked contacts") { sub = .blocked }
                    .accessibilityIdentifier("privacy-blocked")
                NavRow(title: "Chats secret code") { showChatLockCode = true }
                    .accessibilityIdentifier("privacy-chatlock")
            }
            InfoSectionTitle(text: "In an emergency")
            InfoCard {
                NavRow(title: "Remote destruction",
                       note: "Destroy the data of a lost or stolen device as soon as it next connects, from any other device") { sub = .remoteWipe }
                    .accessibilityIdentifier("privacy-wipe")
            }
        }
        .navigationDestination(item: $sub) { s in
            switch s {
            case .photo: PhotoPrivacyView()
            case .groups: PrivacyChoiceView(kind: .groups)
            case .messages: PrivacyChoiceView(kind: .messages) { _ in republishDirectory() }
            case .calls: PrivacyChoiceView(kind: .calls)
            case .blocked: BlockedContactsView()
            case .appLock: AppLockSettingsView()
            case .remoteWipe: RemoteWipeView()
            case .voice: VoiceDisguiseView()
            }
        }
        .overlay { if showChatLockCode { ChatLockCodeDialog(onDismiss: { showChatLockCode = false }) } }
        .overlay { if chooseDisguise { DisguiseChoiceDialog(onClose: { chooseDisguise = false; disguise = Disguise.shared.kind != nil }) } }
    }

    // Takes effect on the relays at once (the entry published again, with or without the key).
    private func republishDirectory() {
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        Task { _ = await Publisher.publishDirectory(couraId: id, pubkeyHex: pub, privkey: sk, relays: RelayPool()) }
    }
}
