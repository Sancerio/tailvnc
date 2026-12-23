import XCTest

final class TailVNCUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(remote: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-ui-testing"]
        if remote { app.launchArguments += ["-ui-testing-remote", "-hasSeenGestureGuide", "YES"] }
        app.launch()
        return app
    }

    func testAddingAComputerNeedsAnAddressAndSignIn() {
        let app = launch(remote: false)

        let add = app.buttons["addComputerButton"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()

        let host = app.textFields["hostField"]
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["usernameField"].exists)
        XCTAssertTrue(app.secureTextFields["passwordField"].exists)
        XCTAssertFalse(app.buttons["connectButton"].isEnabled)
        XCTAssertTrue(app.buttons["connectButton"].isHittable)

        host.tap()
        host.typeText("example.test\n")
        app.textFields["usernameField"].typeText("demo")
        app.buttons["saveButton"].tap()
        XCTAssertTrue(app.buttons["computer-example.test"].waitForExistence(timeout: 5))
    }

    func testZoomButtonAndPinchToggleTheFit() {
        let app = launch(remote: true)

        let viewport = app.otherElements["remoteViewport"]
        XCTAssertTrue(viewport.waitForExistence(timeout: 5))
        let zoom = app.buttons["zoomButton"]
        XCTAssertEqual(zoom.label, "Zoom in")

        viewport.pinch(withScale: 2, velocity: 1)
        XCTAssertTrue(zoom.wait(for: \.label, toEqual: "Fit screen", timeout: 3))
        zoom.tap()
        XCTAssertTrue(zoom.wait(for: \.label, toEqual: "Zoom in", timeout: 3))
    }

    func testKeyboardOpensInOneTapWithModifierKeys() {
        let app = launch(remote: true)

        let keyboard = app.buttons["keyboardToggleButton"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        keyboard.tap()

        let command = app.buttons["modifier-Command"]
        XCTAssertTrue(command.waitForExistence(timeout: 3))
        command.tap()
        XCTAssertEqual(command.value as? String, "On for next key")

        app.buttons["hideKeyboardButton"].tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
    }
}
