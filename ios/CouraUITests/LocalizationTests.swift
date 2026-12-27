import XCTest

// The app in another language: the system language picks the string table made from the Android
// translations (fr.lproj, ar.lproj…). Screenshots of the first screens in French and Arabic.
final class LocalizationTests: XCTestCase {
    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    func testFrenchAndArabic() {
        for (lang, locale) in [("fr", "fr_FR"), ("ar", "ar_SA")] {
            let app = XCUIApplication()
            app.launchArguments = ["-uitestReset", "-AppleLanguages", "(\(lang))", "-AppleLocale", locale]
            app.launch()
            sleep(2)
            shot("90-welcome-\(lang).png")
            app.terminate()
        }
    }
}
