import XCTest

// Turns Tor on in the simulator and waits until it is connected (its log says "Bootstrapped
// 100%"), with a screenshot of the Network page: the tor library really runs inside the app.
final class TorTests: XCTestCase {
    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    func testTorConnects() throws {
        let app = XCUIApplication()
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
        app.buttons["menu"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "menu-settings").firstMatch.tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "settings-network").firstMatch.tap()
        let row = app.descendants(matching: .any).matching(identifier: "torRow").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        // The switch sits at the row's right end.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.25)).tap()
        sleep(2)
        shot("80-tor-starting.png")
        let status = app.descendants(matching: .any).matching(identifier: "torStatus").firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10), "the Tor status shows")
        let active = NSPredicate(format: "label CONTAINS 'IP hidden' OR label CONTAINS 'IP masquée'")
        expectation(for: active, evaluatedWith: status)
        waitForExpectations(timeout: 180)
        shot("81-tor-active.png")

        // Through Tor: the Android test ID is looked up on the relays (directory and keys) over
        // the SOCKS port, then its conversation opens.
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.buttons["newConversation"].tap()
        let idField = app.textFields["newConvId"]
        XCTAssertTrue(idField.waitForExistence(timeout: 10))
        idField.tap()
        idField.typeText(SendTests.androidId)
        app.buttons["newConvOpen"].tap()
        XCTAssertTrue(app.textFields["messageField"].waitForExistence(timeout: 90), "the relays answer through Tor")
        shot("82-tor-chat.png")
    }
}
