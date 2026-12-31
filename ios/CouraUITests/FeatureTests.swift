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
    // The screen may still be settling: tap until the keyboard is up (as SendTests).
    private func focus(_ field: XCUIElement) {
        for _ in 0..<4 {
            field.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 3) { return }
            sleep(1)
        }
    }
    private func back() { if app.buttons["back"].firstMatch.waitForExistence(timeout: 3) { app.buttons["back"].firstMatch.tap(); sleep(1) } }
    // Back to the chat list, however deep: back until its + button shows (a skipped back left the test in Settings).
    private func home() {
        for _ in 0..<8 where !app.buttons["newConversation"].exists {
            if app.buttons["back"].firstMatch.waitForExistence(timeout: 3) { app.buttons["back"].firstMatch.tap() }
            else if app.buttons["tab-chats"].exists { app.buttons["tab-chats"].tap() }
            sleep(1)
        }
        // Not there: what the screen shows, for the log.
        if !app.buttons["newConversation"].exists { shot("199-not-home.png") }
    }

    func testNewScreens() throws {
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
        home()

        // A draft: typed in a conversation, not sent; back in the list it shows "Draft: …".
        app.buttons["newConversation"].tap()
        let idField = app.textFields["newConvId"]
        if idField.waitForExistence(timeout: 10) {
            idField.tap()
            idField.typeText(SendTests.androidId)
            app.buttons["newConvOpen"].tap()
            let message = app.textFields["messageField"]
            if message.waitForExistence(timeout: 60) {
                focus(message)
                message.typeText("Draft kept, not sent")
                back()
                sleep(1)
                shot("127-draft-in-list.png")
            }
        }

        // An ephemeral room, shown as a group: a message, the attachment sheet, a poll.
        if app.buttons["newConversation"].waitForExistence(timeout: 10) {
            app.buttons["newConversation"].tap()
            tap("feed-newroom")
            let roomName = app.textFields.firstMatch
            if roomName.waitForExistence(timeout: 10) {
                roomName.tap()
                roomName.typeText("UI test room")
                tap("createRoom")
                let message = app.textFields["messageField"]
                if message.waitForExistence(timeout: 60) {
                    focus(message)
                    message.typeText("Hello room")
                    tap("sendMessage")
                    sleep(3)
                    shot("128-room.png")
                    tap("attachButton")
                    shot("129-room-attach.png")
                    let poll = app.staticTexts["Poll"].firstMatch
                    if poll.waitForExistence(timeout: 5) {
                        poll.tap(); sleep(1)
                        let q = app.textFields["pollQuestion"]
                        if q.waitForExistence(timeout: 5) {
                            q.tap(); q.typeText("Room poll?")
                            let a0 = app.textFields["pollAnswer0"]; a0.tap(); a0.typeText("Yes")
                            let a1 = app.textFields["pollAnswer1"]; a1.tap(); a1.typeText("No")
                            tap("pollSend")
                            sleep(3)
                            shot("130-room-poll.png")
                        }
                    }
                    back()
                }
            }
        }

        // Profile: the one-time link's name asked once on first open (Android), then the one-time
        // link tab and its QR card to share.
        home()
        tap("headerAvatar")
        if any("alertDismiss").waitForExistence(timeout: 5) {
            shot("125-link-name-question.png")
            any("alertDismiss").tap(); sleep(1)
        }
        tap("profileTab1")
        shot("124-one-time-tab.png")
        let share = app.buttons["Share a QR code"].firstMatch
        if share.waitForExistence(timeout: 5) {
            share.tap(); sleep(3)
            shot("126-qr-card-share.png")
        }
    }
}
