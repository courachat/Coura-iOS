import SwiftUI

// "New contact" / "Rename contact", as Android's ContactsScreen dialog: a nickname (words
// capitalized) and the ID (formatted XXX-XXX-XXX as it is typed), Cancel on light grey, Save in blue.
struct ContactDialog: View {
    var prefillId = ""
    var existingName: String? = nil
    let onClose: () -> Void
    @EnvironmentObject var chats: ChatStore
    @Environment(\.colorScheme) private var scheme
    @State private var name = ""
    @State private var id = ""
    @State private var error = ""
    @FocusState private var nameFocused: Bool
    @FocusState private var idFocused: Bool

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
            VStack(alignment: .leading, spacing: 0) {
                (existingName != nil ? Text("Rename contact") : Text("New contact")).font(roboto(18, .bold)).foregroundStyle(Palette.textWhite)
                Text("Save an ID with a nickname").font(roboto(13)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                field(nameFocused) {
                    TextField("", text: $name, prompt: Text("Nickname (e.g. Pappy)").foregroundColor(Palette.textMuted))
                        .font(roboto(15)).foregroundStyle(Palette.textWhite)
                        .textInputAutocapitalization(.words)
                        .focused($nameFocused)
                        .onChange(of: name) { _, v in
                            let capped = v.split(separator: " ", omittingEmptySubsequences: false)
                                .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
                            if capped != v { name = capped }
                            error = ""
                        }
                        .accessibilityIdentifier("contactName")
                }
                .padding(.top, 20)
                // A link contact has no COURA ID to show (its conversation id is internal).
                if !LinkEngine.isLink(prefillId) {
                field(idFocused) {
                    TextField("", text: $id, prompt: Text("COURA ID (e.g. ABC-DEF-GHI)").foregroundColor(Palette.textMuted))
                        .font(mono(15)).kerning(1).foregroundStyle(existingName != nil ? Palette.textMuted : Palette.textWhite)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .disabled(existingName != nil)
                        .focused($idFocused)
                        .onChange(of: id) { _, v in
                            // A rename keeps the id exactly as it is.
                            guard existingName == nil else { return }
                            let raw = String(v.filter { $0.isLetter || $0.isNumber }.uppercased().prefix(9))
                            let formatted = raw.count <= 3 ? raw
                                : raw.count <= 6 ? "\(raw.prefix(3))-\(raw.dropFirst(3))"
                                : "\(raw.prefix(3))-\(raw.dropFirst(3).prefix(3))-\(raw.dropFirst(6))"
                            if formatted != v { id = formatted }
                            error = ""
                        }
                }
                .padding(.top, 12)
                }
                if !error.isEmpty {
                    Text(LocalizedStringKey(error)).font(roboto(12)).foregroundStyle(Palette.danger).padding(.top, 6)
                }
                HStack(spacing: 12) {
                    Button(action: onClose) {
                        Text("Cancel").font(roboto(15, .medium)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(RoundedRectangle(cornerRadius: 12).fill(dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)))
                    }
                    Button(action: save) {
                        Text("Save").font(roboto(15, .semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent))
                    }
                    .accessibilityIdentifier("contactSave")
                }
                .padding(.top, 24)
            }
            .padding(.horizontal, 24).padding(.vertical, 22)
            .background(RoundedRectangle(cornerRadius: 20).fill(dark ? Palette.bgDark2 : .white))
            .padding(.horizontal, 24)
        }
        .onAppear {
            name = existingName ?? ""
            id = prefillId
            nameFocused = true
        }
    }

    // The field being typed in is outlined in blue (Android focusedBorderColor).
    private func field<C: View>(_ focused: Bool, @ViewBuilder _ content: () -> C) -> some View {
        content()
            .padding(.horizontal, 16).frame(height: 56)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(focused ? Palette.appAccent : Palette.border, lineWidth: focused ? 2 : 1))
            .tint(Palette.appAccent)
    }

    private func save() {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { error = "Enter a nickname."; return }
        if id.count < 5 { error = "Invalid ID (format ABC-DEF-GHI)."; return }
        chats.saveContact(id: id, name: name.trimmingCharacters(in: .whitespaces))
        onClose()
    }
}
