import XCTest

// Two accounts on one phone, as Android: a second one added from Settings, then the switch between
// them at once (no restart), each keeping its own ID.
final class AccountsTests: XCTestCase {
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
    private func homeId(is id: String, timeout: TimeInterval = 15) -> Bool {
        let home = any("homeId")
        let p = NSPredicate(format: "label == %@", id)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: p, object: home)], timeout: timeout) == .completed
    }
    private func openAccounts() {
        XCTAssertTrue(app.buttons["menu"].waitForExistence(timeout: 20))
        app.buttons["menu"].tap(); sleep(1)
        tap("menu-settings")
        tap("settings-account")
    }

    func testSecondAccountAndInstantSwitch() throws {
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
        XCTAssertTrue(any("homeId").waitForExistence(timeout: 20))
        let firstId = any("homeId").label
        XCTAssertFalse(firstId.isEmpty)

        // Settings → Add an account → Create a new account, named "Work".
        openAccounts()
        shot("140-add-account.png")
        tap("addAccountCreate")
        let name = app.textFields["accountName"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText("Work")
        shot("141-add-account-form.png")
        tap("accountSubmit")

        // Its own ID and code first, then home on it.
        let idLabel = app.staticTexts["couraId"]
        XCTAssertTrue(idLabel.waitForExistence(timeout: 40), "the new account's ID shows")
        let secondId = idLabel.label
        XCTAssertNotEqual(secondId, firstId, "a different account")
        shot("142-second-account-id.png")
        app.buttons["savedCode"].tap()
        if app.buttons["skipName"].waitForExistence(timeout: 5) { app.buttons["skipName"].tap() }
        XCTAssertTrue(homeId(is: secondId), "home is the second account")

        // The second account writes to the first one, which is not on screen: the first one's own
        // session receives and decrypts it meanwhile (both connected, as Android).
        app.buttons["newConversation"].tap()
        let idField = app.textFields["newConvId"]
        XCTAssertTrue(idField.waitForExistence(timeout: 10))
        idField.tap()
        idField.typeText(firstId)
        app.buttons["newConvOpen"].tap()
        let message = app.textFields["messageField"]
        XCTAssertTrue(message.waitForExistence(timeout: 60), "the conversation with the first account opens")
        for _ in 0..<4 { message.tap(); if app.keyboards.firstMatch.waitForExistence(timeout: 3) { break } }
        message.typeText("Hello from Work")
        tap("sendMessage")
        sleep(3)
        shot("145-sent-to-first-account.png")
        if app.buttons["back"].firstMatch.exists { app.buttons["back"].firstMatch.tap(); sleep(1) }
        // Received in the background before the switch: the first account's list shows it at once.
        sleep(20)

        // Back to the first one, at once.
        openAccounts()
        shot("143-switch-account.png")
        tap("account-primary")
        XCTAssertTrue(homeId(is: firstId, timeout: 10), "home is the first account again, without a restart")
        let received = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Hello from Work")).firstMatch
        XCTAssertTrue(received.waitForExistence(timeout: 15), "the first account received the message while the other one was on screen")
        shot("144-first-account-again.png")

        // And to the second again: still there.
        openAccounts()
        let other = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'account-' AND identifier != 'account-primary'")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 10))
        other.tap()
        XCTAssertTrue(homeId(is: secondId, timeout: 10), "the second account kept its ID")

        // Both survive a restart, the one on screen first.
        app.terminate()
        app.launchArguments = ["-uitestNoOffers"]
        app.launch()
        XCTAssertTrue(homeId(is: secondId, timeout: 20), "the second account is still the one on screen after a restart")
    }
}
