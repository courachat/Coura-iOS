import SwiftUI

// App-wide choices kept on the phone, as Android's ThemeState and AirplaneModeState: the theme
// (system, light or dark) and COURA's airplane mode, which cuts every relay connection.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    enum ThemeMode: String { case system, light, dark }

    @Published var themeMode: ThemeMode {
        didSet { UserDefaults.standard.set(themeMode.rawValue, forKey: "coura.theme") }
    }
    @Published var airplane: Bool {
        didSet {
            UserDefaults.standard.set(airplane, forKey: "coura.airplane")
            // As Android AirplaneModeState.set: what changed, said.
            guard airplane != oldValue else { return }
            let text = airplane ? "Airplane mode on: COURA no longer sends or receives anything" : "✓ Reconnected"
            Task { @MainActor in Toast.shared.show(text) }
        }
    }

    // The app language code (AppLanguage), empty for the system one.
    @Published var language: String {
        didSet { UserDefaults.standard.set(language, forKey: "coura.language") }
    }

    // Message text size id (MessageFontSize).
    @Published var messageFontSize: String {
        didSet { UserDefaults.standard.set(messageFontSize, forKey: "coura.fontSize") }
    }

    private init() {
        messageFontSize = UserDefaults.standard.string(forKey: "coura.fontSize") ?? "normal"
        language = UserDefaults.standard.string(forKey: "coura.language") ?? ""
        themeMode = ThemeMode(rawValue: UserDefaults.standard.string(forKey: "coura.theme") ?? "") ?? .system
        airplane = UserDefaults.standard.bool(forKey: "coura.airplane")
    }

    // Read from the network code, off the main thread.
    static var airplaneOn: Bool { UserDefaults.standard.bool(forKey: "coura.airplane") }

    var colorScheme: ColorScheme? {
        switch themeMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}
