import XCTest

// Sends a text from the fixed test account (9U2-GUW-GBZ, see PublishTests) to an Android account,
// to check an Android phone receives what an iPhone sends.
final class SendTests: XCTestCase {
    static let androidId = "A8E-WN8-PAP"

    func testSendsATextToAndroid() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-uitestReset"]
        app.launch()
        app.buttons["haveAccount"].tap()
        let field = app.textFields["codeField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(PublishTests.testCode)
        app.buttons["restore"].tap()

        // Published first, so the recipient can check who writes and answer.
        let status = app.staticTexts["publishStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        expectation(for: NSPredicate(format: "label BEGINSWITH 'Directory: '"), evaluatedWith: status)
        waitForExpectations(timeout: 60)

        let to = app.textFields["sendTo"]
        to.tap()
        to.typeText(SendTests.androidId)
        let text = app.textFields["sendText"]
        text.tap()
        text.typeText(" (\(Date().formatted(date: .omitted, time: .standard)))")
        app.buttons["sendButton"].tap()

        let sendStatus = app.staticTexts["sendStatus"]
        expectation(for: NSPredicate(format: "label BEGINSWITH 'Sent on' OR label BEGINSWITH 'Failed'"), evaluatedWith: sendStatus)
        waitForExpectations(timeout: 90)
        print("SEND RESULT: \(sendStatus.label)")
        if let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty {
            try? XCUIScreen.main.screenshot().pngRepresentation
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("20-sent.png"))
        }
        XCTAssertTrue(sendStatus.label.hasPrefix("Sent on"), sendStatus.label)

        // On request only (run started with wait_reply): waits up to 10 minutes for a reply from the
        // Android account, on the session this run just set up, and shows it decrypted.
        guard ProcessInfo.processInfo.environment["WAIT_REPLY"] == "1" else { return }
        let reply = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", SendTests.androidId + ":")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 600), "a reply from the Android account arrives")
        print("REPLY RECEIVED: \(reply.label)")
        if let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty {
            try? XCUIScreen.main.screenshot().pngRepresentation
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("30-received.png"))
        }
    }
}
