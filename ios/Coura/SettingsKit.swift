import SwiftUI

// Pieces shared by the settings pages, as on Android: the page header, Material's switch with
// COURA's colors, and the rows (title + grey text, then a switch, a chevron or a value).

struct PageHeader: View {
    let title: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text(LocalizedStringKey(title)).font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
        }
    }
}

// A settings page: header, then the cards on the light grey page.
struct SettingsPage<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: title)
            ScrollView {
                VStack(spacing: 0) { content }.padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

// Material 3 switch: 52×32 track; on = accent track and a 24 pt white thumb, off = grey track with a
// border and a 16 pt white thumb.
struct CouraSwitch: View {
    @Binding var isOn: Bool
    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule().fill(isOn ? Palette.appAccent : Palette.surfaceBg2)
            if !isOn { Capsule().stroke(Palette.border, lineWidth: 2) }
            Circle().fill(.white)
                .frame(width: isOn ? 24 : 16, height: isOn ? 24 : 16)
                .padding(.horizontal, isOn ? 4 : 8)
        }
        .frame(width: 52, height: 32)
        .animation(.easeInOut(duration: 0.15), value: isOn)
        .onTapGesture { isOn.toggle() }
    }
}

struct ToggleRow: View {
    let title: String
    let note: String
    @Binding var isOn: Bool
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite).fixedSize(horizontal: false, vertical: true)
                Text(LocalizedStringKey(note)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            CouraSwitch(isOn: $isOn)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
    }
}

// Title, optional value and note, chevron.
struct NavRow: View {
    let title: String
    var value: String? = nil
    var note: String? = nil
    // Current value on the right, before the chevron.
    var trailing: String? = nil
    var action: () -> Void = {}
    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite).fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    if let value { Text(LocalizedStringKey(value)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true) }
                    if let note {
                        Text(LocalizedStringKey(note)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let trailing { Text(LocalizedStringKey(trailing)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true).padding(.trailing, -12) }
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Palette.textMuted).frame(width: 22, height: 22)
            }
            .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// Title and note, the current choice in blue on the right with a small down arrow.
struct ChoiceRow: View {
    let title: String
    let note: String
    let value: String
    var action: () -> Void = {}
    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite).fixedSize(horizontal: false, vertical: true)
                    Text(LocalizedStringKey(note)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(LocalizedStringKey(value)).font(roboto(14)).foregroundStyle(Palette.accentBlue).padding(.leading, 12)
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Palette.accentBlue).frame(width: 18, height: 18).padding(.leading, 2)
            }
            .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// A choice kept on the phone, with Android's default.
@propertyWrapper
struct Pref: DynamicProperty {
    @AppStorage private var value: Bool
    init(wrappedValue: Bool, _ key: String) { _value = AppStorage(wrappedValue: wrappedValue, "coura.pref." + key) }
    var wrappedValue: Bool {
        get { value }
        nonmutating set { value = newValue }
    }
    var projectedValue: Binding<Bool> { $value }
}
