import XCTest

// Screenshots of the screens added to match Android (folder encryption, call and file server
// forms, one-time link name question and QR card, a draft in the chat list), to compare with the
// Android app.
final class FeatureTests: XCTestCase {
    private var app: XCUIApplication!

    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }
    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    private func tap(_ id: String, wait: TimeInterval = 10) {
        let e = any(id)
        XCTAssertTrue(e.waitForExistence(timeout: wait), id + " shows")
        e.tap()
        sleep(1)
    }
    private func back() { if app.buttons["back"].firstMatch.exists { app.buttons["back"].firstMatch.tap(); sleep(1) } }

    func testNewScreens() throws {
        app = XCUIApplication()
        app.launchArguments = ["-uitestReset", "-uitestNoOffers"]
        app.launch()
        app.buttons["haveAccount"].tap()
        let field = app.textFields["codeField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(PublishTests.testCode)
        app.buttons["restore"].tap()
        if app.buttons["backupOfferSkip"].waitForExistence(timeout: 30) { app.buttons["backupOfferSkip"].tap() }
        XCTAssertTrue(app.buttons["menu"].waitForExistence(timeout: 20))

        // Files tab → Encrypt a folder.
        tap("tab-coura")
        shot("120-files-tab.png")
        tap("homeFolder")
        shot("121-encrypt-folder.png")
        back()

        // Settings → Network → Calls → add a server (TURN form with login and test); Files → add.
        tap("tab-chats")
        app.buttons["menu"].tap(); sleep(1)
        tap("menu-settings")
        tap("settings-network")
        tap("servers-calls")
        app.swipeUp(); sleep(1)
        tap("addOtherServer")
        shot("122-add-call-server.png")
        back(); back()
        tap("servers-files")
        app.swipeUp(); sleep(1)
        tap("addOtherServer")
        shot("123-add-file-server.png")
        back(); back(); back(); back()

        // A draft: typed in a conversation, not sent; back in the list it shows "Draft: …".
        app.buttons["newConversation"].tap()
        let idField = app.textFields["newConvId"]
        if idField.waitForExistence(timeout: 10) {
            idField.tap()
            idField.typeText(SendTests.androidId)
            app.buttons["newConvOpen"].tap()
            let message = app.textFields["messageField"]
            if message.waitForExistence(timeout: 60) {
                message.tap()
                message.typeText("Draft kept, not sent")
                back()
                sleep(1)
                shot("127-draft-in-list.png")
            }
        }

        // Profile → one-time link tab → share a QR code: the name question first.
        tap("headerAvatar")
        tap("profileTab1")
        shot("124-one-time-tab.png")
        let share = app.buttons["Share a QR code"].firstMatch
        if share.waitForExistence(timeout: 5) {
            share.tap(); sleep(2)
            shot("125-link-name-question.png")
            if any("alertDismiss").exists { any("alertDismiss").tap(); sleep(3) }
            shot("126-qr-card-share.png")
        }
    }
}
