import XCTest

// Drives the account screens in the simulator: creates an account, notes its ID and code, erases it,
// recovers it with the code and checks the same ID comes back. A screenshot is kept at each step
// (written where CI collects them: TEST_RUNNER_SCREENSHOTS_DIR, passed as SCREENSHOTS_DIR).
final class AccountFlowTests: XCTestCase {
    private var shotIndex = 0

    private func shot(_ name: String) {
        shotIndex += 1
        guard let dir = ProcessInfo.processInfo.environment["SCREENSHOTS_DIR"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d-%@.png", shotIndex, name))
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
    }

    func testCreateThenRecoverGivesTheSameId() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-uitestReset"]
        app.launch()
        shot("welcome")

        app.buttons["newUser"].tap()
        let idLabel = app.staticTexts["couraId"]
        XCTAssertTrue(idLabel.waitForExistence(timeout: 30), "the new account's ID shows")
        let createdId = idLabel.label
        let code = app.staticTexts["recoveryCode"].label
        XCTAssertEqual(code.filter { $0.isLetter || $0.isNumber }.count, 48, "a 48-character recovery code")
        shot("new-account")

        app.buttons["savedCode"].tap()
        // The optional name, skipped.
        if app.buttons["skipName"].waitForExistence(timeout: 5) { shot("display-name"); app.buttons["skipName"].tap() }
        XCTAssertTrue(app.descendants(matching: .any)["homeId"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.descendants(matching: .any)["homeId"].label, createdId)
        shot("home")

        // Kept across a restart.
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["homeId"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.descendants(matching: .any)["homeId"].label, createdId, "the account survives a restart")

        // Erased, then recovered with its code.
        app.terminate()
        app.launchArguments = ["-uitestReset"]
        app.launch()
        app.buttons["haveAccount"].tap()
        let field = app.textFields["codeField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeCode(code)
        shot("recovery")
        app.buttons["restore"].tap()
        // The backup offer shown right after a recovery (Android BackupOfferScreen).
        if app.buttons["backupOfferSkip"].waitForExistence(timeout: 30) { app.buttons["backupOfferSkip"].tap() }
        XCTAssertTrue(app.descendants(matching: .any)["homeId"].waitForExistence(timeout: 30))
        XCTAssertEqual(app.descendants(matching: .any)["homeId"].label, createdId, "the code gives back the same ID")
        shot("recovered")
    }
}
