import XCTest

// The sharing half of QR server transfer, driven the way a person drives it.
// The payload itself is covered by ServerLinkTests; what this adds is that
// the code is actually reachable and actually renders — a QR sheet that
// never appears, or appears blank, is not something a unit test can catch.
final class ShareServerUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    // The server list is synced through NSUbiquitousKeyValueStore, which
    // outlives an app reinstall, so a run cannot assume an empty list — an
    // earlier run's server is still there. Each run therefore names its own,
    // and removes it again at the end.
    private let serverName = "UITest \(UUID().uuidString.prefix(8))"

    func testASavedServerCanBeSharedAsACode() {
        let app = XCUIApplication()
        app.launchArguments += ["-com.apple.CoreData.SQLDebug", "0"]
        app.launch()

        addServer(app, name: serverName, host: "pi.local")

        let row = app.staticTexts[serverName]
        XCTAssertTrue(row.waitForExistence(timeout: 5), "the saved server should appear in the list")

        row.press(forDuration: 1.2)
        app.buttons["Share…"].tap()

        XCTAssertTrue(app.navigationBars["Share Server"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["pi.local:443"].exists,
                      "the sheet should name the endpoint the code encodes")
        // The image is the whole point of the screen, so assert it rendered
        // rather than trusting that the sheet opened.
        XCTAssertTrue(app.images.firstMatch.exists, "the QR code should render")

        app.buttons["Done"].tap()
        removeServer(app, named: serverName)
    }

    private func removeServer(_ app: XCUIApplication, named name: String) {
        let row = app.staticTexts[name]
        guard row.waitForExistence(timeout: 5) else { return }
        row.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertFalse(row.waitForExistence(timeout: 3), "the test's own server should be cleaned up")
    }

    // Port is left at its default: what it carries is covered by
    // ServerLinkTests, and driving a number pad here buys nothing.
    private func addServer(_ app: XCUIApplication, name: String, host: String) {
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["Add Manually"].tap()

        let form = app.sheets.firstMatch.exists ? app.sheets.firstMatch : app
        form.textFields["Friendly name"].tap()
        form.textFields["Friendly name"].typeText(name)
        form.textFields["host or relay.example.com"].tap()
        form.textFields["host or relay.example.com"].typeText(host)

        app.buttons["Save"].tap()
    }
}
