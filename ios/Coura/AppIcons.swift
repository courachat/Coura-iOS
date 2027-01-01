import SwiftUI

// Appearance → App icon (Android AppIconScreen / AppIconManager): COURA's whale in four colors, or
// a plain-looking icon (calculator, weather, notes, calendar). iOS's alternate app icons, each an
// icon set of the asset catalog; the picker shows a small copy of each.
struct AppIconChoice: Identifiable, Equatable {
    let id: String          // the alternate icon's name, "" for the main one
    let label: String
    var isDefault: Bool { id.isEmpty }
    var preview: String { "prev_" + (id.isEmpty ? "AppIcon" : id) }
}

@MainActor
enum AppIcons {
    static let all: [AppIconChoice] = [
        AppIconChoice(id: "", label: "Coura"),
        AppIconChoice(id: "AppIcon-Blue", label: "Coura Blue"),
        AppIconChoice(id: "AppIcon-Black", label: "Coura Black"),
        AppIconChoice(id: "AppIcon-Midnight", label: "Coura Night"),
        AppIconChoice(id: "AppIcon-Calculator", label: "Calculator"),
        AppIconChoice(id: "AppIcon-Weather", label: "Weather"),
        AppIconChoice(id: "AppIcon-Notes", label: "Notes"),
        AppIconChoice(id: "AppIcon-Calendar", label: "Calendar"),
    ]

    // While disguised, the icon shown is the cover's: the choice is the one kept for later.
    static var current: AppIconChoice {
        let name = Disguise.shared.kind != nil ? (UserDefaults.standard.string(forKey: Disguise.prevIconKey) ?? "")
            : (UIApplication.shared.alternateIconName ?? "")
        return all.first { $0.id == name } ?? all[0]
    }

    // As Android AppIconManager.setVariant: while disguised only the choice is saved, so the cover
    // icon stays; it shows once the disguise is turned off.
    static func set(_ choice: AppIconChoice) {
        if Disguise.shared.kind != nil { UserDefaults.standard.set(choice.id, forKey: Disguise.prevIconKey); return }
        guard UIApplication.shared.supportsAlternateIcons, choice.id != (UIApplication.shared.alternateIconName ?? "") else { return }
        UIApplication.shared.setAlternateIconName(choice.isDefault ? nil : choice.id)
    }
}

struct AppIconView: View {
    @State private var selected = AppIcons.current.id
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader(title: "App icon")
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Choose the color of the icon shown on your home screen and app drawer. Notifications keep the default COURA icon.")
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(AppIcons.all) { choice in
                            VStack(spacing: 4) {
                                ZStack(alignment: .bottomTrailing) {
                                    Image(choice.preview).resizable()
                                    .frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(selected == choice.id ? Palette.accentBlue : Palette.border,
                                                                                        lineWidth: selected == choice.id ? 3 : 1).padding(-2))
                                    if selected == choice.id {
                                        ZStack {
                                            Circle().fill(Palette.accentBlue)
                                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                                        }
                                        .frame(width: 20, height: 20).offset(x: 4, y: 4)
                                    }
                                }
                                .frame(width: 60, height: 60)
                                Text(LocalizedStringKey(choice.label)).font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { selected = choice.id; AppIcons.set(choice) }
                            .accessibilityIdentifier("icon-" + (choice.isDefault ? "default" : choice.id))
                        }
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 20)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

