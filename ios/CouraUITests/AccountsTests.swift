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
        // A notification banner (the room poll of another test) may cover the header and take the
        // tap: tapped again once it has gone.
        for _ in 0..<4 {
            // Covered for a moment by the banner: only tapped while it is there, else tried again.
            if app.buttons["menu"].exists && app.buttons["menu"].isHittable { app.buttons["menu"].tap() }
            sleep(1)
            if any("menu-settings").waitForExistence(timeout: 3) { break }
            sleep(4)
        }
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
        field.typeCode(PublishTests.testCode)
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
        // Its own directory entry and keys, published by its own session.
        let status = any("publishStatus")
        let published = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Directory:"), object: status)], timeout: 60) == .completed
        print("SECOND ACCOUNT PUBLISH: \(status.label)")
        XCTAssertTrue(published, "the second account published its directory entry and keys")

        // Back to the first one, at once.
        openAccounts()
        shot("143-switch-account.png")
        tap("account-primary")
        XCTAssertTrue(homeId(is: firstId, timeout: 10), "home is the first account again, without a restart")
        shot("144-first-account-again.png")

        // The first account writes to the second one, which is not on screen: the second one's own
        // session receives and decrypts it meanwhile (both connected, as Android). The second account
        // is brand new, so its published keys are the only ones under its ID.
        app.buttons["newConversation"].tap()
        let idField = app.textFields["newConvId"]
        XCTAssertTrue(idField.waitForExistence(timeout: 10))
        idField.tap()
        idField.typeText(secondId)
        app.buttons["newConvOpen"].tap()
        let message = app.textFields["messageField"]
        if !message.waitForExistence(timeout: 60) {
            shot("145-open-failed.png")
            print("NEW CONVERSATION SCREEN: \(app.staticTexts.allElementsBoundByIndex.prefix(30).map(\.label))")
            XCTFail("the conversation with the second account opens"); return
        }
        for _ in 0..<4 { message.tap(); if app.keyboards.firstMatch.waitForExistence(timeout: 3) { break } }
        message.typeText("Hello Work")
        tap("sendMessage")
        // Its delivery receipt comes from the second account, not on screen: the second tick.
        let delivered = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Delivered")).firstMatch
        _ = delivered.waitForExistence(timeout: 30)
        shot("145-sent-to-second-account.png")
        if app.buttons["back"].firstMatch.exists { app.buttons["back"].firstMatch.tap(); sleep(1) }
        sleep(10)

        // To the second one: the message is already there.
        openAccounts()
        let other = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'account-' AND identifier != 'account-primary'")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 10))
        other.tap()
        XCTAssertTrue(homeId(is: secondId, timeout: 10), "the second account kept its ID")
        let received = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Hello Work")).firstMatch
        XCTAssertTrue(received.waitForExistence(timeout: 15), "the second account received the message while the first one was on screen")
        shot("146-received-in-background.png")

        // Both survive a restart, the one on screen first.
        app.terminate()
        app.launchArguments = ["-uitestNoOffers"]
        app.launch()
        XCTAssertTrue(homeId(is: secondId, timeout: 20), "the second account is still the one on screen after a restart")
    }
}
