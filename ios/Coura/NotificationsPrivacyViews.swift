import SwiftUI

// "Notifications", as Android's NotificationsScreen: messages, calls, then display and delivery.
struct NotificationsView: View {
    @Pref("notifMessages") private var messages = true
    @Pref("conversationSounds") private var conversationSounds = false
    @Pref("notifCalls") private var calls = true
    @Pref("callVibrate") private var vibrate = true
    @Pref("callFullScreen") private var fullScreen = true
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
                NavRow(title: "Customize", note: "Change sound and vibration settings")
                ToggleRow(title: "Conversation sounds", note: "Play a sound when opening a conversation", isOn: $conversationSounds)
            }
            InfoSectionTitle(text: "Calls")
            InfoCard {
                ToggleRow(title: "Notifications", note: "Get a notification for incoming calls", isOn: $calls)
                NavRow(title: "Ringtone", note: "Default ringtone")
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
                // iOS wakes the app through Apple's push service (Android's FCM mode).
                NavRow(title: "Background reception", value: "Push notifications")
                NavRow(title: "Notifications on the lock screen", note: "Choose whether COURA content shows when the phone is locked")
            }
        }
        .overlay {
            if showContent {
                RadioDialog(title: "Notification content",
                            options: [("full", "Name and content"), ("name_only", "Name only"), ("none", "Neither name nor content")],
                            initial: content, onCancel: { showContent = false }) { key in
                    content = key
                    showContent = false
                }
            }
        }
    }
}

// "Privacy", as Android's PrivacyScreen: who can see and reach me, app protection, conversations,
// and remote destruction.
struct PrivacyView: View {
    @Pref("incognitoKeyboard") private var incognito = true
    @Pref("disguiseMode") private var disguise = false
    @Pref("hideCallIp") private var hideIp = false
    @Pref("keyMode") private var keyMode = false
    @Pref("linkApproval") private var linkApproval = false
    @Pref("stripMetadata") private var stripMetadata = true

    var body: some View {
        SettingsPage(title: "Privacy") {
            InfoSectionTitle(text: "Who can see and reach me")
            InfoCard {
                NavRow(title: "Profile photo", value: "My contacts")
                NavRow(title: "Groups", value: "My contacts")
                NavRow(title: "Messages", value: "Everyone")
                NavRow(title: "Calls", value: "My contacts")
            }
            InfoSectionTitle(text: "App protection")
            InfoCard {
                NavRow(title: "App lock", value: "Off")
                ToggleRow(title: "Incognito keyboard",
                          note: "Ask your keyboard not to remember what you type in Coura (works with most keyboards)",
                          isOn: $incognito)
                ToggleRow(title: "Disguise mode",
                          note: "When this mode is on, COURA shows up as a harmless app on your device, hiding its identity from prying eyes.",
                          isOn: $disguise)
            }
            InfoSectionTitle(text: "Conversations")
            InfoCard {
                ToggleRow(title: "Hide my IP address during calls",
                          note: "Your calls go through a relay server: the other person does not see your IP address. Quality may be slightly lower. Always on with a one-time link.",
                          isOn: $hideIp)
                ToggleRow(title: "Key mode",
                          note: "Add an extra layer of encryption to your conversations with a secret key that you share only with your recipient",
                          isOn: $keyMode)
                ToggleRow(title: "Ask for my approval for link connections",
                          note: "When someone uses your QR code or invitation link, you see the name they give and accept or decline before the conversation opens",
                          isOn: $linkApproval)
                ToggleRow(title: "Remove metadata from photos and videos",
                          note: "Location, date, phone model and other hidden information are removed before sending. Turn off only to send an original, for example as evidence.",
                          isOn: $stripMetadata)
                NavRow(title: "Disguise my voice", value: "Off")
                NavRow(title: "Blocked contacts")
                NavRow(title: "Chats secret code")
            }
            InfoSectionTitle(text: "In an emergency")
            InfoCard {
                NavRow(title: "Remote destruction",
                       note: "Destroy the data of a lost or stolen device as soon as it next connects, from any other device")
            }
        }
    }
}
