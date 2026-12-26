import SwiftUI

// "Chats", as Android's ChatSettingsScreen: messages, display, then media and storage.
struct ChatSettingsView: View {
    @Pref("readReceipts") private var readReceipts = false
    @Pref("deleteTrace") private var deleteTrace = false
    @Pref("linkPreviews") private var linkPreviews = true
    @Pref("chatPreviews") private var chatPreviews = true
    @Pref("enterSends") private var enterSends = false

    var body: some View {
        SettingsPage(title: "Chats") {
            InfoSectionTitle(text: "Messages")
            InfoCard {
                NavRow(title: "Disappearing messages", note: "Set how long before messages disappear from conversations",
                       trailing: "Off")
                ToggleRow(title: "Read receipts", note: "Off: you no longer send read receipts and no longer receive any.",
                          isOn: $readReceipts)
                ToggleRow(title: "Keep a trace of messages deleted remotely",
                          note: "Off: you no longer leave \"This message was deleted\" and no longer see any.",
                          isOn: $deleteTrace)
            }
            InfoSectionTitle(text: "Display")
            InfoCard {
                ToggleRow(title: "Generate link previews", note: "Fetch link previews from the website when you send a message.",
                          isOn: $linkPreviews)
                ToggleRow(title: "Show message previews",
                          note: "Show the last message and its icon in the conversation list. When off, the list shows only the name and time.",
                          isOn: $chatPreviews)
                ToggleRow(title: "Enter key sends", note: "The Enter key sends the message instead of starting a new line.",
                          isOn: $enterSends)
            }
            InfoSectionTitle(text: "Media and storage")
            InfoCard {
                NavRow(title: "Quality of photos and videos sent", value: "Standard")
                NavRow(title: "Automatic download", value: "Photos")
                NavRow(title: "Storage", value: "0 B")
            }
        }
    }
}
