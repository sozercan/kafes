import XCTest

/// Uses the app against the mock host, as `scripts/test-ios.sh` does, and keeps screenshots.
final class SessionTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    override func tearDown() {
        keepScreenshot("end")
        app.terminate()
    }

    private func keepScreenshot(_ name: String) {
        // Let the picture and animations arrive.
        Thread.sleep(forTimeInterval: 1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(self.name.split(separator: " ").last?.dropLast() ?? "") \(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func launch(_ environment: [String: String] = [:]) throws {
        guard let host = ProcessInfo.processInfo.environment["KAFES_TEST_HOST"] else {
            throw XCTSkip("Set KAFES_TEST_HOST to the address of a mock host.")
        }
        app.launchEnvironment = environment.merging(["KAFES_MOCK_HOST": host]) { first, _ in first }
        app.launch()
    }

    private var canvas: XCUIElement { app.descendants(matching: .any)["canvas"].firstMatch }

    private func waitForCanvas(_ format: String, _ argument: String, file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format, argument), object: canvas)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 60), .completed,
                       "\(canvas.debugDescription)", file: file, line: line)
    }

    private func choose(_ item: String) {
        let menu = app.buttons["menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 30))
        menu.tap()
        let button = app.buttons[item].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 30), item)
        button.tap()
    }

    func testConnectForm() {
        app.launchEnvironment = [:]
        app.launch()
        XCTAssertTrue(app.textFields["Name or address"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Connect"].isEnabled, "nothing to connect to yet")
        keepScreenshot("form")
    }

    func testThePasswordStaysWithItsPC() {
        app.launchEnvironment = [:]
        app.launch()
        let host = app.textFields["Name or address"]
        XCTAssertTrue(host.waitForExistence(timeout: 20))
        for (field, text) in [(host, "one"), (app.textFields["User name"], "me"), (app.secureTextFields["Password"], "secret")] {
            field.tap()
            field.typeText(text)
        }
        XCTAssertTrue(app.buttons["Connect"].isEnabled)
        // It can have scrolled out of view.
        if host.frame.minY < 60 {
            // Not on the keyboard, which covers the lower half of an iPhone on its side.
            func place(_ y: CGFloat) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)) }
            place(0.25).press(forDuration: 0.05, thenDragTo: place(0.48))
        }
        host.tap()
        host.typeText("2")
        XCTAssertFalse(app.buttons["Connect"].isEnabled)
    }

    func testDesktop() throws {
        try launch(["KAFES_MOCK_DESKTOP": "1"])
        waitForCanvas("value CONTAINS %@", "×")
        keepScreenshot("desktop")
        // A closed iPhone Duo does not turn.
        if canvas.frame.width > canvas.frame.height {
            let landscape = canvas.value as? String
            XCUIDevice.shared.orientation = .portrait
            // The desktop is resized to the screen without connecting again.
            waitForCanvas("value CONTAINS '×' AND value != %@", landscape ?? "")
            keepScreenshot("portrait")
        }
        app.buttons["menu"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 30))
        keepScreenshot("menu")
        app.buttons["Disconnect"].firstMatch.tap()
        XCTAssertTrue(app.textFields["Name or address"].waitForExistence(timeout: 20))
    }

    func testApps() throws {
        try launch()
        let explorer = app.buttons["File Explorer"].firstMatch
        XCTAssertTrue(explorer.waitForExistence(timeout: 30))
        keepScreenshot("launcher")
        explorer.tap()
        waitForCanvas("label BEGINSWITH %@", "explorer.exe")
        keepScreenshot("app")
        choose("Show Keyboard")
        XCTAssertTrue(app.buttons["Escape"].firstMatch.waitForExistence(timeout: 30))
        app.buttons["Control"].firstMatch.tap()
        keepScreenshot("keyboard")
        app.buttons["Hide keyboard"].firstMatch.tap()
        canvas.swipeLeft()
        // A place, as XCTest can take the canvas for covered just after the menu went away.
        let middle = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 1)
        waitForCanvas("value ENDSWITH %@", "2 shown")
        keepScreenshot("right click")
        middle.tap()
        waitForCanvas("value ENDSWITH %@", "1 shown")
        choose("Close This App")
        XCTAssertTrue(explorer.waitForExistence(timeout: 20))
    }

    func testClearUnmatchedSearchRestoresTheLauncher() throws {
        try launch()
        let search = app.textFields["Search or run"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 30))
        search.tap()
        search.typeText("zzmissing123.exe")
        XCTAssertTrue(app.staticTexts["No matching apps"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Run “zzmissing123.exe”"].exists)
        app.buttons["Clear search"].tap()
        XCTAssertTrue(app.buttons["File Explorer"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["No matching apps"].exists)
    }

    func testPartlyFolded() throws {
        try launch(["KAFES_MOCK_FOLD": "1", "KAFES_MOCK_DESKTOP": "1"])
        waitForCanvas("value CONTAINS %@", "×")
        let trackpad = app.descendants(matching: .any)["trackpad"].firstMatch
        XCTAssertTrue(trackpad.exists)
        XCTAssertGreaterThanOrEqual(trackpad.frame.minY, canvas.frame.maxY)
        trackpad.swipeLeft()
        XCTAssertGreaterThanOrEqual(app.buttons["menu"].firstMatch.frame.minY, canvas.frame.maxY)
        XCTAssertTrue(app.buttons["Show Keyboard"].firstMatch.exists)
        keepScreenshot("trackpad")
    }

    func testClosingKeepsTheLauncherBeingEdited() throws {
        try launch(["KAFES_MOCK_FOLD": "book", "KAFES_MOCK_POSTURES": "1"])
        guard app.frame.width >= 560 else { throw XCTSkip("Open the Duo to test both sides.") }
        let fields = app.textFields.matching(identifier: "Search or run")
        let right = fields.element(boundBy: 1)
        XCTAssertTrue(right.waitForExistence(timeout: 30))
        XCTAssertGreaterThan(right.frame.minX, fields.firstMatch.frame.maxX)
        right.tap()
        right.typeText("notes")
        app.buttons["Change posture"].tap()
        XCTAssertTrue(right.waitForNonExistence(timeout: 10))
        XCTAssertEqual(fields.firstMatch.value as? String, "notes")
        fields.firstMatch.typeText("2")
        XCTAssertEqual(fields.firstMatch.value as? String, "notes2")
    }

    func testChangingPostureKeepsTheFocusedAppAndKeyboard() throws {
        try launch(["KAFES_MOCK_FOLD": "book", "KAFES_MOCK_POSTURES": "1"])
        let menus = app.buttons.matching(identifier: "menu")
        let explorer = app.buttons["File Explorer"].firstMatch
        XCTAssertTrue(explorer.waitForExistence(timeout: 30))
        guard app.frame.width >= 560 else { throw XCTSkip("Open the Duo to test both sides.") }
        XCTAssertTrue(menus.element(boundBy: 1).waitForExistence(timeout: 10))
        explorer.tap()
        waitForCanvas("label BEGINSWITH %@", "explorer.exe")
        app.buttons["Notepad"].firstMatch.tap()
        let notes = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'canvas' AND label BEGINSWITH 'notepad.exe'")).firstMatch
        XCTAssertTrue(notes.waitForExistence(timeout: 30))
        XCTAssertGreaterThan(notes.frame.minX, canvas.frame.maxX)
        keepScreenshot("book")
        let change = app.buttons["Change posture"]
        XCTAssertTrue(change.isHittable)
        change.tap()
        XCTAssertTrue(menus.element(boundBy: 1).waitForNonExistence(timeout: 10))
        XCTAssertTrue(notes.exists)
        XCTAssertLessThanOrEqual(notes.frame.width, 390)
        choose("Readable Size")
        choose("Fit to Screen")
        choose("Thumb Trackpad")
        let pad = app.descendants(matching: .any)["trackpad"].firstMatch
        XCTAssertTrue(pad.waitForExistence(timeout: 10))
        keepScreenshot("closed")
        change.tap()
        XCTAssertTrue(app.buttons["Show Keyboard"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertLessThanOrEqual(notes.frame.maxY, pad.frame.minY)
        app.buttons["Show Keyboard"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Hide keyboard"].firstMatch.waitForExistence(timeout: 10))
        change.tap()
        XCTAssertTrue(menus.element(boundBy: 1).waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Hide keyboard"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(notes.exists)
        keepScreenshot("unfolded")
    }
}
