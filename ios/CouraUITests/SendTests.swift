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
        app.launchArguments = ["-uitestReset", "-uitestNoOffers"]
        app.launch()
        app.buttons["haveAccount"].tap()
        let field = app.textFields["codeField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeCode(PublishTests.testCode)
        app.buttons["restore"].tap()
        // The backup offer shown right after a recovery (Android BackupOfferScreen).
        if app.buttons["backupOfferSkip"].waitForExistence(timeout: 30) { app.buttons["backupOfferSkip"].tap() }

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
        // The screen may still be settling right after it opens: tap again until the keyboard is up.
        for _ in 0..<3 {
            message.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 3) { break }
        }
        message.typeText("Hello from COURA iOS (\(Date().formatted(date: .omitted, time: .standard)))")
        app.buttons["sendMessage"].tap()

        // Sent once a relay took it: the clock gives way to a tick.
        let bubble = app.descendants(matching: .any).matching(identifier: "bubbleSent").firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10))
        sleep(20)
        shot("20-sent.png")
        // Long press on the message: the selection bar and the reactions; a reaction, an edit, a
        // reply by swiping, the delete dialog and the forward screen.
        bubble.press(forDuration: 1.0)
        sleep(1)
        shot("21-msg-select.png")
        let thumbs = app.descendants(matching: .any).matching(identifier: "react-👍").firstMatch
        if thumbs.waitForExistence(timeout: 3) {
            thumbs.tap()
            sleep(4)
            shot("21b-reacted.png")
        }
        bubble.press(forDuration: 1.0)
        sleep(1)
        let edit = app.buttons["msgsel-edit"]
        if edit.waitForExistence(timeout: 3) {
            edit.tap()
            sleep(1)
            message.typeText(" ✎")
            shot("21c-editing.png")
            app.buttons["sendMessage"].tap()
            sleep(4)
            shot("21d-edited.png")
        }
        let start = bubble.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 160, dy: 0)))
        sleep(1)
        shot("21e-replying.png")
        if app.buttons["composerClose"].exists {
            message.tap()
            message.typeText("Reply from COURA iOS")
            app.buttons["sendMessage"].tap()
            sleep(6)
            shot("21f-replied.png")
        }
        bubble.press(forDuration: 1.0)
        sleep(1)
        if app.buttons["msgsel-delete"].waitForExistence(timeout: 3) {
            app.buttons["msgsel-delete"].tap()
            sleep(1)
            shot("21g-delete-dialog.png")
            app.buttons["deleteCancel"].tap()
            sleep(1)
        }
        // Pin it (duration asked), the banner at the top.
        if app.buttons["msgsel-pin"].exists {
            app.buttons["msgsel-pin"].tap()
            sleep(1)
            shot("21i-pin-duration.png")
            app.buttons["alertConfirm"].tap()
            sleep(2)
            shot("21j-pinned.png")
            bubble.press(forDuration: 1.0)
            sleep(1)
        }
        if app.buttons["msgsel-forward"].exists {
            app.buttons["msgsel-forward"].tap()
            sleep(2)
            shot("21h-forward.png")
            app.buttons["forwardBack"].tap()
            sleep(1)
        }
        if app.buttons["msgsel-close"].exists { app.buttons["msgsel-close"].tap() }
        // A group offered back after the recovery (rejoin offer) may cover the screen.
        if app.buttons["rejoinDecline"].exists { app.buttons["rejoinDecline"].tap(); sleep(1) }
        // Search in the conversation, from the ⋮ menu.
        app.buttons["chatMenu"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "chatMenu-search").firstMatch.tap()
        let chatSearch = app.textFields["chatSearchField"]
        if chatSearch.waitForExistence(timeout: 3) {
            chatSearch.typeText("Hello")
            sleep(1)
            shot("22-chat-search.png")
            app.buttons["searchClose"].tap()
            sleep(1)
        }
        // The security check, from the ⋮ menu.
        app.buttons["chatMenu"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "chatMenu-verify").firstMatch.tap()
        sleep(2)
        shot("23-security-check.png")
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        // The "+" attachments sheet.
        let attach = app.buttons["attachButton"]
        if attach.waitForExistence(timeout: 3) {
            attach.tap()
            sleep(1)
            shot("23b-attach-sheet.png")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
            sleep(1)
        }
        // The call button: its menu, then a voice call screen, hung up.
        let callButton = app.buttons["chatCall"]
        if callButton.waitForExistence(timeout: 3) {
            callButton.tap()
            sleep(1)
            shot("23c-call-menu.png")
            app.descendants(matching: .any).matching(identifier: "call-audio").firstMatch.tap()
            // The simulator asks for the microphone once: allowed.
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            for label in ["Allow", "OK", "Autoriser"] where springboard.buttons[label].waitForExistence(timeout: 2) {
                springboard.buttons[label].tap(); break
            }
            sleep(3)
            shot("23d-call-screen.png")
            let end = app.buttons["endCall"]
            if end.waitForExistence(timeout: 3) { end.tap() }
            sleep(2)
        }
        app.buttons["back"].tap()
        sleep(2)
        shot("25-list.png")
        app.buttons["search"].tap()
        let search = app.textFields["searchField"]
        if search.waitForExistence(timeout: 5) {
            search.typeText("Hello")
            sleep(1)
            shot("25b-search.png")
        }
        app.buttons["search"].tap()
        sleep(1)
        for (tab, name) in [("calls", "26-calls.png"), ("contacts", "27-contacts.png"), ("coura", "28-files.png")] {
            app.descendants(matching: .any).matching(identifier: "tab-" + tab).firstMatch.tap()
            sleep(1)
            shot(name)
            // The call link sheet, opened from the Calls tab, then closed.
            if tab == "calls" {
                let create = app.buttons["createCallLink"]
                if create.waitForExistence(timeout: 3) {
                    create.tap()
                    sleep(4)
                    shot("26-call-link-sheet.png")
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
                    sleep(1)
                }
            }
        }
        app.descendants(matching: .any).matching(identifier: "tab-chats").firstMatch.tap()
        sleep(1)
        // Long press: the selection bar, the delete dialog, then locking the chat with a new secret
        // code, finding it again by typing the code in the search, and unlocking it.
        let conv = app.descendants(matching: .any).matching(identifier: "conv-" + SendTests.androidId).firstMatch
        conv.press(forDuration: 1.0)
        sleep(1)
        shot("26a-conv-select.png")
        app.buttons["sel-delete"].tap()
        sleep(1)
        shot("26b-delete-dialog.png")
        app.buttons["deleteCancel"].tap()
        sleep(1)
        app.buttons["sel-lock"].tap()
        let lockCode = app.secureTextFields["lockCode"]
        if lockCode.waitForExistence(timeout: 5) {
            lockCode.tap(); lockCode.typeText("4321")
            let lockConfirm = app.secureTextFields["lockConfirm"]
            lockConfirm.tap(); lockConfirm.typeText("4321")
            shot("26c-lock-setup.png")
            app.buttons["alertConfirm"].tap()
            sleep(3)
            shot("26d-locked-hidden.png")
            app.buttons["search"].tap()
            let field = app.textFields["searchField"]
            if field.waitForExistence(timeout: 5) {
                field.typeText("4321")
                sleep(5)
                shot("26e-locked-chats.png")
                conv.press(forDuration: 1.0)
                sleep(1)
                app.buttons["sel-unlock"].tap()
                sleep(1)
                app.buttons["back"].tap()
                sleep(1)
            }
        }
        // The ⋮ menu, then my profile (name typed, ID copied), then the same screens in dark theme.
        app.buttons["menu"].tap()
        sleep(1)
        shot("50-menu.png")
        app.descendants(matching: .any).matching(identifier: "menu-profile").firstMatch.tap()
        sleep(1)
        shot("51-profile.png")
        // The one-time link's name, asked once on first open (Android): skipped.
        let skipName = app.descendants(matching: .any).matching(identifier: "alertDismiss").firstMatch
        if skipName.waitForExistence(timeout: 3) { skipName.tap(); sleep(1) }
        app.descendants(matching: .any).matching(identifier: "profileName").firstMatch.tap()
        let nameField = app.textFields["profileNameField"]
        if nameField.waitForExistence(timeout: 5) {
            nameField.typeText("iPhone test\n")
            sleep(1)
            shot("52-profile-named.png")
        }
        app.descendants(matching: .any).matching(identifier: "profileTab1").firstMatch.tap()
        sleep(1)
        shot("53-profile-link.png")
        app.buttons["back"].tap()
        sleep(1)
        app.buttons["menu"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "menu-settings").firstMatch.tap()
        sleep(1)
        shot("54-settings.png")
        app.swipeUp()
        sleep(1)
        shot("55-settings-end.png")
        app.swipeDown()
        app.descendants(matching: .any).matching(identifier: "settings-appearance").firstMatch.tap()
        sleep(1)
        shot("56-appearance.png")
        app.descendants(matching: .any).matching(identifier: "appearance-theme").firstMatch.tap()
        sleep(1)
        shot("57-theme-picker.png")
        app.buttons["Cancel"].tap()
        sleep(1)
        // The language: French chosen in the app, the screen follows at once, then back to the system one.
        app.descendants(matching: .any).matching(identifier: "appearance-language").firstMatch.tap()
        sleep(1)
        shot("57b-language-picker.png")
        app.descendants(matching: .any).matching(identifier: "lang-fr").firstMatch.tap()
        app.buttons["OK"].tap()
        sleep(1)
        shot("57c-appearance-fr.png")
        app.descendants(matching: .any).matching(identifier: "appearance-language").firstMatch.tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "lang-system").firstMatch.tap()
        app.buttons["OK"].tap()
        sleep(1)
        // Bubble color and wallpaper: a set picked, shown in the live preview.
        let looks = app.descendants(matching: .any).matching(identifier: "appearance-looks").firstMatch
        if looks.waitForExistence(timeout: 3) {
            looks.tap()
            sleep(2)
            app.descendants(matching: .any).matching(identifier: "bubble-violet").firstMatch.tap()
            sleep(2)
            shot("57d-bubble-wallpaper.png")
            app.descendants(matching: .any).matching(identifier: "bubble-blue").firstMatch.tap()
            app.buttons["back"].firstMatch.tap()
            sleep(1)
        }
        app.buttons["back"].tap()
        sleep(1)
        for (row, name) in [("notifications", "58-notifications.png"), ("privacy", "59-privacy.png"), ("chats", "59b-chats.png"), ("network", "59c-network.png"), ("invite", "59d-invite.png"), ("help", "59e-help.png")] {
            app.descendants(matching: .any).matching(identifier: "settings-" + row).firstMatch.tap()
            sleep(1)
            shot(name)
            app.swipeUp()
            sleep(1)
            shot(name.replacingOccurrences(of: ".png", with: "-end.png"))
            app.buttons["back"].tap()
            sleep(1)
        }
        // Privacy's sub-pages: who can reach me, blocked contacts, the chats secret code.
        app.descendants(matching: .any).matching(identifier: "settings-privacy").firstMatch.tap()
        sleep(1)
        for (row, name) in [("photo", "59f-privacy-photo.png"), ("groups", "59g-privacy-groups.png"), ("messages", "59h-privacy-messages.png"),
                            ("calls", "59i-privacy-calls.png"), ("blocked", "59j-blocked.png")] {
            app.descendants(matching: .any).matching(identifier: "privacy-" + row).firstMatch.tap()
            sleep(1)
            shot(name)
            app.buttons["back"].tap()
            sleep(1)
        }
        // App lock: no Face ID on the simulator, so turning it on first sets a COURA code; turning
        // it off asks for that code.
        app.descendants(matching: .any).matching(identifier: "privacy-applock").firstMatch.tap()
        sleep(1)
        shot("59l-app-lock.png")
        app.descendants(matching: .any).matching(identifier: "lockSwitch").firstMatch.tap()
        sleep(1)
        let typePin = {
            for d in ["1", "3", "5", "7"] { app.buttons["pin-" + d].tap() }
            app.buttons["pinConfirm"].tap()
            sleep(1)
        }
        if app.buttons["pin-1"].waitForExistence(timeout: 3) {
            shot("59m-pin-setup.png")
            typePin()
            typePin()
            shot("59n-app-lock-on.png")
            app.descendants(matching: .any).matching(identifier: "lockSwitch").firstMatch.tap()
            sleep(1)
            if app.buttons["pin-1"].waitForExistence(timeout: 3) {
                shot("59o-pin-entry.png")
                typePin()
            }
        }
        shot("59lz-after-lock.png")
        if app.buttons["back"].firstMatch.exists { app.buttons["back"].firstMatch.tap() }
        sleep(1)
        // Back on Privacy, whatever screen the lock steps left: open it again, or go back further.
        for _ in 0..<4 {
            if app.descendants(matching: .any).matching(identifier: "privacy-applock").firstMatch.exists { break }
            let privacy = app.descendants(matching: .any).matching(identifier: "settings-privacy").firstMatch
            if privacy.exists { privacy.tap() }
            else if app.buttons["back"].firstMatch.exists { app.buttons["back"].firstMatch.tap() }
            else if app.buttons["alertDismiss"].exists { app.buttons["alertDismiss"].tap() }
            sleep(1)
        }
        app.swipeUp()
        app.descendants(matching: .any).matching(identifier: "privacy-chatlock").firstMatch.tap()
        sleep(1)
        shot("59k-chatlock-change.png")
        app.buttons["alertDismiss"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "privacy-wipe").firstMatch.tap()
        sleep(1)
        shot("59p-remote-wipe.png")
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.buttons["back"].tap()
        sleep(1)
        // Backup and recovery: the COURA code set above is asked first (no Face ID here).
        app.descendants(matching: .any).matching(identifier: "settings-recovery").firstMatch.tap()
        sleep(1)
        if app.buttons["pin-1"].waitForExistence(timeout: 3) {
            for d in ["1", "3", "5", "7"] { app.buttons["pin-" + d].tap() }
            app.buttons["pinConfirm"].tap()
            sleep(2)
        }
        shot("59q-recovery-hub.png")
        app.descendants(matching: .any).matching(identifier: "recovery-code").firstMatch.tap()
        sleep(1)
        shot("59r-recovery-code.png")
        app.buttons["recoveryReveal"].tap()
        sleep(1)
        shot("59s-recovery-revealed.png")
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        // Network and servers → Messages: the relays with their live ping, then "Add a relay".
        app.descendants(matching: .any).matching(identifier: "settings-network").firstMatch.tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "servers-messages").firstMatch.tap()
        sleep(6)
        shot("59u-relays.png")
        app.swipeUp()
        app.buttons["addRelay"].tap()
        sleep(1)
        shot("59v-add-relay.png")
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        // Help: the user guide, one topic, the legal texts.
        app.descendants(matching: .any).matching(identifier: "settings-help").firstMatch.tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "help-hub-guide").firstMatch.tap()
        sleep(1)
        shot("59w-guide.png")
        app.descendants(matching: .any).matching(identifier: "help-first-steps").firstMatch.tap()
        sleep(1)
        shot("59x-guide-topic.png")
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.swipeUp()
        app.descendants(matching: .any).matching(identifier: "help-hub-legal").firstMatch.tap()
        sleep(1)
        shot("59y-legal.png")
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        app.buttons["back"].firstMatch.tap()
        sleep(1)
        // The destroy dialog, cancelled.
        app.swipeUp()
        app.descendants(matching: .any).matching(identifier: "settings-destroy").firstMatch.tap()
        if app.buttons["pin-1"].waitForExistence(timeout: 3) {
            for d in ["1", "3", "5", "7"] { app.buttons["pin-" + d].tap() }
            app.buttons["pinConfirm"].tap()
            sleep(2)
        }
        shot("59t-destroy-dialog.png")
        if app.buttons["destroyCancel"].exists { app.buttons["destroyCancel"].tap() }
        sleep(1)
        app.swipeDown()
        app.buttons["back"].tap()
        sleep(1)
        app.buttons["menu"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "menu-theme").firstMatch.tap()
        sleep(2)
        shot("60-dark-list.png")
        app.buttons["menu"].tap()
        sleep(1)
        shot("61-dark-menu.png")
        app.descendants(matching: .any).matching(identifier: "menu-profile").firstMatch.tap()
        sleep(1)
        shot("62-dark-profile.png")
        app.buttons["back"].tap()
        sleep(1)
        app.buttons["conv-" + SendTests.androidId].tap()
        sleep(2)
        shot("63-dark-chat.png")
        app.buttons["chatMenu"].tap()
        sleep(1)
        shot("64-chat-menu.png")
        // Not saved yet: "Add to contacts" opens the New contact dialog with the ID filled in.
        app.descendants(matching: .any).matching(identifier: "chatMenu-contact").firstMatch.tap()
        let contactName = app.textFields["contactName"]
        XCTAssertTrue(contactName.waitForExistence(timeout: 5))
        contactName.typeText("Android")
        shot("64b-new-contact.png")
        app.buttons["contactSave"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "chatTitle").firstMatch.tap()
        sleep(1)
        shot("65-contact-info.png")
        app.swipeUp()
        sleep(1)
        shot("66-contact-info-end.png")
        app.buttons["back"].tap()
        sleep(1)
        // The saved contact in the Contacts tab: its card, then its selection bar.
        app.buttons["back"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "tab-contacts").firstMatch.tap()
        sleep(1)
        shot("67-contacts-saved.png")
        let contactRow = app.descendants(matching: .any).matching(identifier: "contact-" + SendTests.androidId).firstMatch
        contactRow.tap()
        sleep(1)
        shot("67b-contact-card.png")
        app.buttons["back"].tap()
        sleep(1)
        contactRow.press(forDuration: 1.0)
        sleep(1)
        shot("67c-contact-select.png")
        app.buttons["sel-close"].tap()
        app.descendants(matching: .any).matching(identifier: "tab-chats").firstMatch.tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "conv-" + SendTests.androidId).firstMatch.tap()
        sleep(1)
        // A group with the Android account, created from the main menu, and a first message in it.
        // Only in the runs that wait for a reply: each run would otherwise add a group on the Android side.
        if ProcessInfo.processInfo.environment["WAIT_REPLY"] == "1" {
        app.buttons["back"].tap()
        sleep(1)
        app.buttons["menu"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "menu-new_group").firstMatch.tap()
        let groupName = app.textFields["groupName"]
        XCTAssertTrue(groupName.waitForExistence(timeout: 5))
        groupName.tap()
        groupName.typeText("IOS GROUP")
        app.buttons["member-" + SendTests.androidId].tap()
        shot("70-new-group.png")
        app.buttons["createGroup"].tap()
        let groupField = app.textFields["messageField"]
        XCTAssertTrue(groupField.waitForExistence(timeout: 60), "the group opens once announced")
        for _ in 0..<3 {
            groupField.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 3) { break }
        }
        groupField.typeText("Hello group from COURA iOS")
        app.buttons["sendMessage"].tap()
        sleep(15)
        shot("71-group-chat.png")
        app.descendants(matching: .any).matching(identifier: "groupTitle").firstMatch.tap()
        sleep(1)
        shot("71b-group-info.png")
        app.buttons["back"].tap()
        sleep(1)
        app.buttons["groupMenu"].tap()
        sleep(1)
        shot("71c-group-menu.png")
        app.descendants(matching: .any).matching(identifier: "menu-search").firstMatch.tap()
        let groupSearch = app.textFields["chatSearchField"]
        if groupSearch.waitForExistence(timeout: 3) {
            groupSearch.typeText("group")
            sleep(1)
            shot("71d-group-search.png")
            app.buttons["searchClose"].tap()
            sleep(1)
        }
        app.buttons["back"].tap()
        sleep(1)
        shot("72-list-with-group.png")
        app.descendants(matching: .any).matching(identifier: "conv-" + SendTests.androidId).firstMatch.tap()
        sleep(1)
        }

        guard ProcessInfo.processInfo.environment["WAIT_REPLY"] == "1" else { return }
        let reply = app.descendants(matching: .any).matching(identifier: "bubbleReceived").firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 600), "a reply from the Android account arrives")
        print("REPLY RECEIVED: \(reply.label)")
        shot("30-received.png")
        // The group: a message from the Android account arrives there too.
        app.buttons["back"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "group-IOS GROUP").firstMatch.tap()
        let groupReply = app.descendants(matching: .any).matching(identifier: "groupBubbleReceived").firstMatch
        XCTAssertTrue(groupReply.waitForExistence(timeout: 300), "a group message from the Android account arrives")
        shot("31-group-received.png")
        app.buttons["back"].tap()
        sleep(1)
        app.descendants(matching: .any).matching(identifier: "conv-" + SendTests.androidId).firstMatch.tap()
        sleep(1)
        app.buttons["back"].tap()
        sleep(2)
        shot("40-list.png")
    }
}
