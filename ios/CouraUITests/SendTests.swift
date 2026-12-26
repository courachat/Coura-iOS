import XCTest

// From the fixed test account (9U2-GUW-GBZ, see PublishTests), through the real screens: the
// new-conversation button, the Android account's ID, a text written and sent in the chat screen.
// On request (wait_reply), waits for the Android account's reply in the same chat.
final class SendTests: XCTestCase {
    static let androidId = "A8E-WN8-PAP"

    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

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
        let status = app.descendants(matching: .any)["publishStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        expectation(for: NSPredicate(format: "label BEGINSWITH 'Directory: '"), evaluatedWith: status)
        waitForExpectations(timeout: 60)
        shot("15-list-empty.png")

        app.buttons["newConversation"].tap()
        let idField = app.textFields["newConvId"]
        XCTAssertTrue(idField.waitForExistence(timeout: 10))
        idField.tap()
        idField.typeText(SendTests.androidId)
        shot("17-new-conversation.png")
        app.buttons["newConvOpen"].tap()

        let message = app.textFields["messageField"]
        let opened = message.waitForExistence(timeout: 40)
        if !opened { shot("18-link-failed.png") }
        XCTAssertTrue(opened, "the ID is checked on the relays, then the chat opens")
        message.tap()
        message.typeText("Hello from COURA iOS (\(Date().formatted(date: .omitted, time: .standard)))")
        app.buttons["sendMessage"].tap()

        // Sent once a relay took it: the clock gives way to a tick.
        let bubble = app.descendants(matching: .any).matching(identifier: "bubbleSent").firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10))
        sleep(20)
        shot("20-sent.png")
        app.buttons["back"].tap()
        sleep(2)
        shot("25-list.png")
        for (tab, name) in [("calls", "26-calls.png"), ("contacts", "27-contacts.png"), ("coura", "28-files.png")] {
            app.descendants(matching: .any)["tab-" + tab].tap()
            sleep(1)
            shot(name)
        }
        app.descendants(matching: .any)["tab-chats"].tap()
        sleep(1)
        app.buttons["conv-" + SendTests.androidId].tap()
        sleep(1)

        guard ProcessInfo.processInfo.environment["WAIT_REPLY"] == "1" else { return }
        let reply = app.descendants(matching: .any).matching(identifier: "bubbleReceived").firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 600), "a reply from the Android account arrives")
        print("REPLY RECEIVED: \(reply.label)")
        shot("30-received.png")
        app.buttons["back"].tap()
        sleep(2)
        shot("40-list.png")
    }
}
