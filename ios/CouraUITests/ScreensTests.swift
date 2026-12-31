import XCTest

// Walks through the protection screens (profile, privacy, app lock and its lock screen, chat lock
// code, remote destruction, account destruction, disguise mode with its notepad cover) and takes a
// screenshot of each, to compare with the Android app.
final class ScreensTests: XCTestCase {
    private var app: XCUIApplication!

    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }
    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    private func tap(_ id: String, wait: TimeInterval = 10) {
        // A group offered back after the recovery may cover the screen: declined.
        if app.buttons["rejoinDecline"].exists { app.buttons["rejoinDecline"].tap(); sleep(1) }
        let e = any(id)
        XCTAssertTrue(e.waitForExistence(timeout: wait), id + " shows")
        e.tap()
        sleep(1)
    }
    private func back() { app.buttons["back"].firstMatch.tap(); sleep(1) }
    private func pin(_ code: String) {
        for d in code { tap("pin-" + String(d), wait: 5) }
        if any("pinConfirm").exists { any("pinConfirm").tap(); sleep(1) }
    }
    // The switch sits at the row's right end.
    private func toggle(_ id: String) {
        let row = any(id)
        XCTAssertTrue(row.waitForExistence(timeout: 10), id + " shows")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        sleep(1)
    }

    func testProtectionScreens() throws {
        app = XCUIApplication()
        app.launchArguments = ["-uitestReset", "-uitestNoOffers"]
        app.launch()
        app.buttons["haveAccount"].tap()
        let field = app.textFields["codeField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeCode(PublishTests.testCode)
        app.buttons["restore"].tap()
        if app.buttons["backupOfferSkip"].waitForExistence(timeout: 30) { app.buttons["backupOfferSkip"].tap() }
        XCTAssertTrue(app.buttons["menu"].waitForExistence(timeout: 20))
        shot("90-home.png")

        app.buttons["menu"].tap(); sleep(1)
        tap("menu-settings")
        shot("91-settings.png")
        tap("settings-profile")
        shot("92-profile.png")
        // The one-time link's name, asked once on first open (Android): skipped.
        if any("alertDismiss").waitForExistence(timeout: 3) { any("alertDismiss").tap(); sleep(1) }
        back()

        tap("settings-privacy")
        shot("94-privacy.png")
        tap("privacy-photo")
        shot("95-privacy-photo.png")
        back()

        // App lock: the settings, the code chosen twice, then the settings with the lock on.
        tap("privacy-applock")
        shot("96-applock.png")
        tap("lockSwitch")
        shot("97-applock-setup.png")
        pin("1234")
        pin("1234")
        shot("98-applock-on.png")
        back()

        tap("privacy-chatlock")
        shot("99-chatlock-code.png")
        if any("alertDismiss").exists { any("alertDismiss").tap(); sleep(1) }

        app.swipeUp(); sleep(1)
        shot("100-privacy-bottom.png")
        tap("privacy-wipe")
        shot("101-remote-wipe.png")
        back()

        // Disguise mode: the choice, then COURA sent to the background and brought back: the lock
        // screen, then the notepad cover.
        app.swipeDown(); sleep(1)
        toggle("privacy-disguise")
        shot("102-disguise-choice.png")
        app.buttons["📝 Notes"].firstMatch.tap()
        sleep(2)
        shot("103-disguise-on.png")
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        sleep(2)
        shot("104-lock-screen.png")
        if any("pin-1").waitForExistence(timeout: 5) { pin("1234") }
        sleep(1)
        shot("105-notepad-cover.png")
        // Three taps on the cover's title, then the code: COURA again.
        let title = any("disguiseTitle")
        if title.waitForExistence(timeout: 5) {
            // Three taps within 0.8 s each: by coordinate (no element lookup between them, which took
            // too long on a busy machine), tried again until the code screen shows.
            let spot = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            for _ in 0..<3 {
                spot.tap(); spot.tap(); spot.tap()
                if any("pin-1").waitForExistence(timeout: 3) { break }
            }
            sleep(1)
            shot("106-cover-unlock.png")
            if any("pin-1").waitForExistence(timeout: 5) { pin("1234") }
            sleep(1)
            shot("107-back-in-coura.png")
        }

        // Last: Settings → Destroy account (at the bottom of the list), shown then cancelled.
        if app.buttons["back"].firstMatch.exists { back() }
        app.swipeUp(); sleep(1)
        tap("settings-destroy")
        shot("108-destroy-account.png")
        if any("destroyCancel").exists { any("destroyCancel").tap(); sleep(1) }
    }
}
