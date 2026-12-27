import XCTest

// Opens a fixed test account (always the same ID, so an Android phone can look it up across runs)
// and checks its directory entry and Signal keys reach the relays.
final class PublishTests: XCTestCase {
    // Test account only: its code is public here on purpose.
    static let testCode = "VUZ2-BN73-UW63-ZTXB-XVKW-KKSH-8VZB-8UAQ-W6RT-NNRQ-QGX7-48QT"

    func testPublishesDirectoryAndKeys() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-uitestReset", "-uitestNoOffers"]
        app.launch()
        app.buttons["haveAccount"].tap()
        let field = app.textFields["codeField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(PublishTests.testCode)
        app.buttons["restore"].tap()
        // The backup offer shown right after a recovery (Android BackupOfferScreen).
        if app.buttons["backupOfferSkip"].waitForExistence(timeout: 30) { app.buttons["backupOfferSkip"].tap() }

        let status = app.descendants(matching: .any)["publishStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        // Published once at least one relay accepted each event.
        let published = NSPredicate(format: "label BEGINSWITH 'Directory: ' AND NOT (label CONTAINS 'Directory: 0 ') AND NOT (label CONTAINS 'Keys: 0 ')")
        expectation(for: published, evaluatedWith: status)
        waitForExpectations(timeout: 60)
        print("TEST ACCOUNT ID: \(app.descendants(matching: .any)["homeId"].label) — \(status.label)")

        if let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("10-published.png")
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
        }
    }
}
